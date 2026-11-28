-- 20261128030000_money_still_owed.sql — night 2026-11-28, S4: the database knows what is still owed
-- after card disputes and refunds, in any event order (Codex audit 2026-11-28: P4-01, P4-05, P3-01,
-- P1-04, P2-11, P2-07).
--
-- WHAT WAS WRONG. Nothing stored what is still owed. It was read from the status and from
-- refund_cents (written once), and two event arms wrote them as if they were the whole debt:
--   P3-01: a card dispute lost for any part of the charge marked the payment refunded, so a ban
--          asked nothing back, and the rest had no line when no refund had been asked.
--   P1-04: a refund made by hand, recorded before the late success of a cancelled payment, wrote
--          refund_cents = that refund, and the success then skipped the full refund.
--   P2-11: the same refund_cents made a withdrawn no-show claim skip the full refund.
--   P4-05: deletion took voided, failed and refunded as final, and payment_refund_owed took refunded
--          as final, while a refund was still owed.
--   P4-01: deletion read only in-app disputes, never a card dispute after the payout.
--   P2-07: the notice timer never told a card dispute (finish bank).
--
-- WHAT CHANGES. No new column or table. What came back to the customer = Stripe's refunds
-- (refunded_cents) + the card disputes lost (NEW payment_lost_dispute_cents); what is still owed =
-- the refund asked (refund_cents) less that, read only through payment_refund_owed.
-- 1. NEW payment_lost_dispute_cents(payments): the lost disputes' sum; a dispute with no amount
--    counts as the whole charge (as A13-01 counts it, 20261116300400_ready_wait.sql).
-- 2. apply_payment_event(text), replaced whole from 20261128010000_transfer_source.sql (S2). Marked S4:
--    a. a lost dispute marks the payment refunded only when the refunds and the lost disputes cover
--       the charge; otherwise the status stays as it was (held stays held, so a ban or a cancel asks
--       the refund as for any held payment);
--    b. charge.refunded counts the lost disputes before it chooses refunded or partially_refunded;
--    c. a late success on a voided or failed row asks the whole charge back whenever less was asked
--       (a hand refund recorded first no longer hides it).
-- 3. payment_refund_owed(payments), replaced from 20261116300500_refund_owed.sql: the lost disputes
--    count as come back; and a row marked refunded by a partly lost dispute before this file is owed
--    while the refund_after_dispute_lost line lists it (known edge (a) closed).
-- 4. payment_unsettled_for(payments, uuid), replaced from 20261116410000_account_deletion_process.sql:
--    a card dispute the bank has not closed holds both parties, and a refund still owed holds the
--    payer, whatever the status.
-- 5. account_deletion_blockers(), replaced from the same file: the label and the sentence for them.
-- 6. payment_attention, replaced from 20261116290000_money_timers.sql (same columns): a refund asked
--    under a partly lost dispute is refund_after_dispute_lost (or _pending), for the rest; a held
--    payment with a lost dispute and nothing asked is card_dispute_lost; every "refunded below the
--    refund asked" test counts the lost disputes.
-- 7. refund_on_no_show_withdrawn(), replaced from 20261108000000_lean_v1.sql: only a refund the app
--    asked stops the full refund, not one made by hand.
-- 8. notify_attention_admins(), replaced from 20261116420000_admin_attention.sql: each card dispute
--    the bank has not closed is told once (key card_dispute_new:<md5 of the dispute id>).
-- Nothing new is sent by itself: refunds_due still sends nothing on a partly refunded or disputed
-- charge. NO BACKFILL (an UPDATE is a statement scripts/migration-scan.mjs flags): a row a partly
-- lost dispute marked refunded before this file stays refunded; with a refund asked, its line and
-- payment_refund_owed hold; with nothing asked, it still has no line.
-- KNOWN LIMIT (P4-06, not this file): a failed refund with no refund id, arranged outside Stripe,
-- keeps the customer's deletion blocked until a developer corrects the row; refund_failed_before
-- tells the owner.
-- S4b (Gemini review of S4, edited in place, claim n): apply_payment_event finds a transfer event's
-- payment by the transfer recorded (2), closes a dispute created already final (11), asks back what a
-- late success received and notes no refund already covered (10, 15); payment_attention counts an open
-- inquiry as undecided (3), shows the rest less the lost disputes (4), lets a known lost dispute with a
-- refund failure reach refund_failed_before (5) and keeps a card dispute line only while something is
-- left to decide (7); payment_unsettled_for and account_deletion_blockers hold neither party on the rest
-- of a no-show refund by hand (6), free both on a held row whose refund is no longer owed and whose fee
-- is recorded (7) and the payee of an open dispute on a row that never paid them (8);
-- refund_on_no_show_withdrawn leaves a refund recorded or asked with a reason as it is (13);
-- notify_attention_admins tells the new card disputes first (12).
-- Proof: supabase/tests/508_money_still_owed.sql.

begin;

-- ---------------------------------------------------------------------------
-- 1. What the card disputes lost returned to the customer.
-- ---------------------------------------------------------------------------
create or replace function public.payment_lost_dispute_cents(p public.payments)
returns integer
language sql stable
set search_path = public, pg_temp
as $fn$
  select coalesce(sum(coalesce(d.amount_cents, p.charge_amount_cents)), 0)::integer
    from public.payment_disputes d
   where d.payment_id = p.id and d.status = 'lost'
$fn$;
revoke all on function public.payment_lost_dispute_cents(public.payments) from public, anon, authenticated, service_role;
-- The view payment_attention calls it, and a view's functions run with its reader's rights.
grant execute on function public.payment_lost_dispute_cents(public.payments) to service_role;
comment on function public.payment_lost_dispute_cents(public.payments) is
  'S4: the sum of the payment''s card disputes recorded as lost (payment_disputes); a dispute with no amount counts as the whole charge, as A13-01 counts it. With refunded_cents it is what came back to the customer. Read by apply_payment_event, payment_refund_owed and payment_attention. service_role only (the view needs it).';

-- ---------------------------------------------------------------------------
-- 2. apply_payment_event(text), replaced whole from 20261128010000_transfer_source.sql. Same
--    signature, security attributes and ACL (restated). The changes are marked S4.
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
  v_back        integer;           -- S4b (Gemini claim 10): what a late success asks back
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
      -- S4b (Gemini claim 2): a transfer recorded on a payment is that payment's, whatever its metadata
      -- says now; metadata.payment_id finds only a transfer not recorded yet.
      select t.payment_id into v_pid from public.payment_transfers t where t.transfer_ref = v_obj ->> 'id';
      v_pid := coalesce(v_pid, nullif(v_obj -> 'metadata' ->> 'payment_id', '')::uuid);
      if v_pid is not null then
        select * into v_payment from public.payments where id = v_pid for update;
      end if;
    end if;

    -- S2 (Codex P1-07): a transfer id not recorded for this payment yet is this payment's only when it
    -- went to its payee's payout account, from its charge, for its transfer_cents, in usd; each
    -- compared when the transfer carries the key (a Stripe Transfer carries all four). Otherwise nothing
    -- is credited: the event is not applied and event_failed lists it. S2b (Gemini claims 1, 7): the
    -- same check for transfer.reversed, and a transfer recorded on another payment is not this one's.
    if v_payment.id is not null and v_type in ('transfer.created', 'transfer.reversed')
       and not exists (select 1 from public.payment_transfers t where t.transfer_ref = v_obj ->> 'id' and t.payment_id = v_payment.id)
       and ((v_obj ? 'destination' and v_obj ->> 'destination' is distinct from
               (select a.stripe_account_id from public.payment_accounts a where a.user_id = v_payment.payee_id))
            or (v_obj ? 'source_transaction' and v_obj ->> 'source_transaction' is distinct from v_payment.charge_ref)
            or (v_obj ? 'amount' and nullif(v_obj ->> 'amount', '')::integer is distinct from v_payment.transfer_cents)
            or (v_obj ? 'currency' and v_obj ->> 'currency' is distinct from 'usd')) then
      raise exception 'Transfer % does not match payment %: destination, charge, amount or currency', v_obj ->> 'id', v_payment.id;
    end if;

    if v_payment.id is not null and v_type = 'transfer.created' then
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
      -- S4b (Gemini claim 11): a dispute created already won, lost or warning_closed is closed by it.
      if v_type = 'charge.dispute.created' then
        insert into public.payment_disputes (dispute_ref, payment_id, amount_cents, status, closed_at)
        values (v_obj ->> 'id', v_payment.id, nullif(v_obj ->> 'amount', '')::integer, coalesce(v_dispute, 'unknown'),
                case when v_dispute in ('won', 'lost', 'warning_closed') then now() end)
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
        -- S4b (Gemini claim 10): what Stripe received, never more than the charge.
        v_back := least(coalesce(v_received, v_payment.charge_amount_cents), v_payment.charge_amount_cents)::integer;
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
            -- S4 (Codex P3-01): what came back counts the card disputes lost too.
            (case when v_refunded is null then status
                  when status in ('voided', 'failed', 'refunded') then status
                  when greatest(coalesce(refunded_cents, 0), v_refunded)
                       + public.payment_lost_dispute_cents(v_payment) >= charge_amount_cents then 'refunded'
                  else 'partially_refunded' end)
          -- F2: refund.failed has no arm: a person arranges the refund (payment_refund_failures).
          -- S4 (Codex P3-01): refunded only when the refunds and the lost disputes cover the charge; a
          -- dispute lost for part of it leaves the status as it was (the upsert above is already read).
          -- S4b (Gemini claim 11): a dispute created already lost too.
          when v_type in ('charge.dispute.created', 'charge.dispute.closed') and v_dispute = 'lost' then
            (case when status in ('voided', 'failed') then status
                  when coalesce(refunded_cents, 0) + public.payment_lost_dispute_cents(v_payment) >= charge_amount_cents then 'refunded'
                  else status end)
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
        -- S2b (Gemini claim 10): only an id; an expanded charge object records nothing.
        charge_ref = case when v_type = 'payment_intent.succeeded' and jsonb_typeof(v_obj -> 'latest_charge') = 'string'
                          then coalesce(charge_ref, nullif(v_obj ->> 'latest_charge', '')) else charge_ref end,
        -- B1 (c), (e): a charged tip is queued for transfer in this same update, only for the
        -- charge it was minted for (v_queue_tip). See 20261111000000_tip_settlement.sql.
        release_requested_at = case when v_queue_tip then now() else release_requested_at end,
        transfer_cents = case when v_queue_tip then amount_cents - platform_fee_cents else transfer_cents end,
        -- S4 (Codex P1-04): whenever less than the whole charge was asked back (a refund made by hand
        -- and recorded first wrote refund_cents), not only when nothing was. S4b (Gemini claims 10, 15):
        -- what Stripe received (v_back), and not when the refunds and lost disputes already cover it.
        last_error   = case when v_type = 'payment_intent.succeeded' and v_payment.status in ('voided', 'failed')
                             and coalesce(v_payment.refund_cents, 0) < v_back
                             and coalesce(v_payment.refunded_cents, 0) + public.payment_lost_dispute_cents(v_payment) < v_back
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
        -- S4 (Codex P1-04): the whole charge whatever was refunded first, in either event order; a
        -- refund already asked for the whole charge is left as it is. S4b (Gemini claim 10): what
        -- Stripe received when that is less (v_back).
        refund_cents = case when v_type = 'charge.refunded' then coalesce(refund_cents, v_refunded)
                            when v_type = 'payment_intent.succeeded' and v_payment.status in ('voided', 'failed')
                             and coalesce(v_payment.refund_cents, 0) < v_back
                            then v_back
                            else refund_cents end,
        refund_reason = case when v_type = 'payment_intent.succeeded' and v_payment.status in ('voided', 'failed')
                              and coalesce(v_payment.refund_cents, 0) < v_back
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
  'service_role only: applies one stored provider event to its payments row, idempotently. R5b (E-6): a payment_intent.succeeded on a voided or failed row queues a full refund (refund_reason funded_after_void). B1: a payment_intent.succeeded on an unfunded tip holds it and queues the whole tip for transfer when amount_received equals charge_amount_cents. 20261112010200: received_cents, refunded_cents and chargeback_cents record the provider''s facts; a job payment charged a different amount stays held with last_error; transfers are recorded once in payment_transfers (payment_record_transfer / payment_record_reversal); a card dispute clears its block only when won or when an inquiry closes (warning_closed), lost refunds the row, any other closing status keeps the block for a person; payment_intent.payment_failed changes nothing. 20261115000600: every rule reads only this event and durable rows, never another event''s payload; an intent, charge, dispute or refund event finds its row by the intent id (provider_ref), a transfer event by metadata.payment_id (R7-A1); the refund status follows the greatest refunded total and refunded stays refunded; payment_disputes keeps one row per dispute id (created adds it once, closed records its status, the last delivered wins, but lost stays lost) and the money stays blocked while any dispute of the payment is neither won nor warning_closed; refund.failed records the failed refund once per refund id in payment_refund_failures, raises refund_failed_at for a new one, keeps the failed refund in refund_ref when none was recorded, only for the app''s own refund of the current attempt: that attempt began and the refund carries this payment''s metadata.payment_id (R5-A3, R6-A1), and changes no status and no refunded total; charge.refunded never writes refund_ref (R5-A3). 20261128010000 (S2): payment_intent.succeeded records charge_ref (the intent''s latest_charge, only when it is an id) once; a transfer.created or transfer.reversed whose id is not recorded for this payment yet raises unless it went to the payee''s payout account, from charge_ref, for transfer_cents, in usd (each compared when the transfer carries the key), so nothing is credited or parked and event_failed lists it. 20261128030000 (S4): a lost card dispute marks the row refunded only when refunded_cents plus the lost disputes (payment_lost_dispute_cents) cover the charge, otherwise the status stays as it was; charge.refunded counts the lost disputes too; a payment_intent.succeeded on a voided or failed row asks the whole charge back whenever less was asked (a refund made by hand and recorded first). S4b (Gemini review of S4): a transfer event finds its payment by the transfer recorded (payment_transfers) before metadata.payment_id; a dispute created already won, lost or warning_closed is closed by that event, and one created lost counts as one closed lost; a late success asks back what the intent received (amount_received, never more than the charge) and writes its refunding note only while the refunds and the lost disputes cover less than that.';

-- ---------------------------------------------------------------------------
-- 3. payment_refund_owed(payments), replaced from 20261116300500_refund_owed.sql. Same signature,
--    attributes and ACL (restated). The changes are marked S4.
-- ---------------------------------------------------------------------------
create or replace function public.payment_refund_owed(p public.payments)
returns boolean
language sql stable
set search_path = public, pg_temp
as $fn$
  select exists (select 1 from public.payment_refund_failures f
                  where f.payment_id = p.id and f.arranged_at is null)
      or (p.provider = 'stripe'
          and coalesce(p.refund_cents, 0) > 0
          and p.status <> 'refunded'
          -- S4 (Codex P3-01, P4-05): what came back counts the card disputes lost too.
          and coalesce(p.refunded_cents, 0) + public.payment_lost_dispute_cents(p) < p.refund_cents
          and (p.refund_ref is null
               or not exists (select 1 from public.payment_refund_failures f where f.refund_ref = p.refund_ref)))
      -- S4 (known edge (a) closed): a row a partly lost dispute marked refunded before 20261128030000,
      -- while the refund_after_dispute_lost line (20261116300400_ready_wait.sql) lists it, word for word.
      or (p.provider = 'stripe' and p.status = 'refunded'
          and coalesce(p.refund_cents, 0) > 0
          and coalesce(p.refunded_cents, 0) + public.payment_lost_dispute_cents(p) < p.refund_cents
          and exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.status = 'lost')
          and not exists (select 1 from public.payment_refund_failures f where f.payment_id = p.id))
$fn$;
revoke all on function public.payment_refund_owed(public.payments) from public, anon, authenticated;
comment on function public.payment_refund_owed(public.payments) is
  'A9 item g: true when a refund of the payment is in refunds_ready or on payment_attention (a refund line), apart from one known edge (A12-01 (b); S4 closed edge (a): a card dispute lost for part of a charge no longer hides the rest, the lost disputes count as come back, payment_lost_dispute_cents, and a row marked refunded that way before 20261128030000 is owed while refund_after_dispute_lost lists it): with refund_ref null the answer stays true after a failed refund was arranged another way outside Stripe, until a developer corrects the row. That is: a failed refund not yet arranged (resolve_refund_failure); or a stripe refund asked (refund_cents > 0), not refunded, with the refunded total below it, either not recorded as sent (refund_ref null) or recorded and not the refund that failed. False once Stripe refunded it, or once the refund recorded on the payment failed and was arranged another way. A later failure makes it true again. No client grant: a security definer function owned by postgres calls it.';

-- ---------------------------------------------------------------------------
-- 4. payment_unsettled_for(payments, uuid), replaced from 20261116410000_account_deletion_process.sql.
--    Same signature, attributes and ACL (restated). The changes are marked S4.
-- ---------------------------------------------------------------------------
create or replace function public.payment_unsettled_for(p public.payments, p_user uuid)
returns boolean
language sql
stable
set search_path = public, pg_temp
as $fn$
  select (p.payer_id = p_user or p.payee_id = p_user)
    and (
      p.status is null
      -- An allow-list of terminal values, so an unclassified or newly added status counts as unsettled.
      or (p.status not in ('released', 'paid_out', 'refunded', 'partially_refunded', 'failed', 'voided')
          -- A10-05 (decision 7): but a held stripe row whose whole charge is directed to a refund
          -- (refund_cents = charge_amount_cents, no transfer) and on which no refund is owed: its refund
          -- failed and was arranged another way (resolve_refund_failure), and the row never leaves held.
          -- Owed is the money lane's one rule (payment_refund_owed); an unknown answer keeps it open.
          -- S4b (Gemini claim 7): or the whole charge directed to a refund and a transfer, the transfer
          -- recorded (a late cancel whose refund came back through a lost card dispute, its fee recorded
          -- by hand: the row never leaves held). While the fee is not sent, both still wait.
          and not coalesce(
                p.status = 'held'
                and p.provider = 'stripe'
                and coalesce(p.refund_cents, 0) > 0
                and p.refund_cents + coalesce(p.transfer_cents, 0) = p.charge_amount_cents
                and (coalesce(p.transfer_cents, 0) = 0 or p.transfer_ref is not null)
                and not public.payment_refund_owed(p),
                false))
      -- partially_refunded is written only by charge.refunded, on a stripe row; a sandbox row finalised
      -- in the statement that wrote it.
      or (
        p.status = 'partially_refunded'
        and p.provider = 'stripe'
        and (
          -- No release asked for: refunded in part outside the app, the rest held until a person
          -- decides who gets it. Either side may still be owed it. S4b (Gemini claim 6): not when the
          -- whole charge is asked back and nothing is sent to the payee (a no-show claim withdrawn after
          -- a refund by hand): the rest is the payer's, held by the refund owed below.
          (p.release_requested_at is null
           and not (coalesce(p.refund_cents, 0) = p.charge_amount_cents and coalesce(p.transfer_cents, 0) = 0))
          -- A14 review: the worker waits while the fee (or the tip) is still in transfers_due.
          or (p.payee_id = p_user and coalesce(p.transfer_cents, 0) > 0 and p.transfer_ref is null)
          -- The customer waits while a refund of the payment is owed (A10-05, decision 7: the money
          -- lane's payment_refund_owed; a failed refund that was arranged no longer blocks, a new
          -- failure blocks again). An unknown answer counts as owed.
          or (p.payer_id = p_user and coalesce(public.payment_refund_owed(p), true))
        )
      )
      -- S4 (Codex P4-01): a card dispute the bank has not closed holds both parties, whatever the
      -- status (a dispute after the payout too). It ends when the bank's close is applied.
      -- S4b (Gemini claim 8): the payee only while the payment can still pay them: not on a voided,
      -- failed or refunded row that never sent them a transfer.
      or (exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.closed_at is null)
          and (p.payer_id = p_user or p.status not in ('voided', 'failed', 'refunded')
               or exists (select 1 from public.payment_transfers t where t.payment_id = p.id)))
      -- S4 (Codex P4-05): a refund still owed holds the payer, whatever the status (a cancelled
      -- payment charged late; the rest after a partly lost dispute). An unknown answer counts as owed.
      or (p.payer_id = p_user and coalesce(public.payment_refund_owed(p), true))
    )
$fn$;
revoke all on function public.payment_unsettled_for(public.payments, uuid) from public, anon, authenticated, service_role;
comment on function public.payment_unsettled_for(public.payments, uuid) is
  'production-36h S1 M3: true while this payment still moves money to or from p_user (the payer or the payee): any status outside released, paid_out, refunded, partially_refunded, failed and voided, but for a held stripe row whose whole charge is directed to a refund (refund_cents = charge_amount_cents, no transfer) with no refund owed (A10-05: a failed refund arranged another way); and a stripe partially_refunded row while no release was asked for (a refund made outside the app, the rest held), for the payee while its fee or tip is still queued (transfer_cents > 0, no transfer_ref), for the payer while a refund is owed. Owed is public.payment_refund_owed(payments), the money lane''s one rule, never copied here; an unknown answer counts as owed. Stable: it reads payment_refund_failures through that rule. The one rule account_deletion_blockers reads. Called only inside definer functions. S4 (20261128030000): whatever the status, a card dispute the bank has not closed (payment_disputes.closed_at null) holds both parties, and a refund owed holds the payer. S4b (Gemini review of S4): the open dispute holds the payee only while the payment can still pay them (not a voided, failed or refunded row with no transfer recorded); a partly refunded row with no release asked holds both only while the whole charge is not asked back with nothing for the payee; the held exception (A10-05) also covers a held stripe row whose whole charge is directed to a refund no longer owed and a transfer that is recorded.';

-- ---------------------------------------------------------------------------
-- 5. account_deletion_blockers(), replaced from 20261116410000_account_deletion_process.sql. Same
--    signature (exempt from the guard by it, 20261116400500 section 8), attributes and ACL
--    (restated). The changes are marked S4.
-- ---------------------------------------------------------------------------
create or replace function public.account_deletion_blockers()
returns table (kind text, ref_id uuid, label text, detail text)
language sql
stable
security definer
set search_path = public, pg_temp
as $function$
  with me as (select auth.uid() as uid)
  select b.kind, b.ref_id, b.label, b.detail
  from (
    -- Jobs the caller posted or is assigned to, not yet in a terminal state.
    select
      'job'::text as kind,
      j.id as ref_id,
      coalesce(nullif(btrim(j.title), ''), 'Untitled job') as label,
      -- No 'open' or 'draft' branch: both are terminal for this gate (see the
      -- header), so neither can reach this CASE.
      case j.status::text
        when 'assigned'    then 'A worker is assigned to this job.'
        when 'in_progress' then 'Work is underway on this job.'
        else 'This job has not reached a final state yet.'
      end as detail,
      1 as sort_group,
      j.created_at as sort_key
    from public.jobs j
    cross join me
    where me.uid is not null
      and (j.client_id = me.uid or j.assigned_worker_id = me.uid)
      and (
        j.status is null
        or j.status not in ('completed', 'cancelled', 'open', 'draft')
      )

    union all

    -- Money that has not finished moving, in either direction.
    select
      case when p.payee_id = me.uid
        then 'payment_incoming'::text
        else 'payment_outgoing'::text
      end as kind,
      coalesce(p.job_id, p.id) as ref_id,
      -- S4 (Codex P4-01): a card dispute the bank has not closed has its own label and sentence.
      case when exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.closed_at is null)
             then 'Card dispute'
           when p.payee_id = me.uid
        then 'Payment owed to you'
        else 'Payment you sent'
      end as label,
      case
        when exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.closed_at is null)
          then 'A bank is reviewing a dispute about this payment. This account can be deleted after the bank decides.'
        -- S4 (Codex P4-05): reachable only by a refund still owed to the payer (payment_unsettled_for).
        when p.status in ('released', 'paid_out', 'refunded', 'failed', 'voided')
          then 'Your refund for this payment has not reached your card yet.'
        else
      case p.status::text
        when 'held'               then 'This payment is being held for a job and has not been released.'
        when 'unfunded'           then 'This payment has not been funded yet.'
        when 'pending'            then 'This payment has not settled yet.'
        when 'authorized'         then 'This payment is authorized but has not been held or released.'
        -- Reachable only by a stripe row payment_unsettled_for keeps open: the rest still held (M3),
        -- the payee's fee or tip still queued (A14 review), or a refund still owed to the payer
        -- (payment_refund_owed, A10-05).
        when 'partially_refunded' then
          case
            -- S4b (Gemini claim 6): as payment_unsettled_for, not when the whole charge is asked back
            -- with nothing for the payee (then only the payer is held: the refund owed).
            when p.release_requested_at is null
                 and not (coalesce(p.refund_cents, 0) = p.charge_amount_cents and coalesce(p.transfer_cents, 0) = 0)
              then 'Part of this payment was refunded, and the rest is still held until support decides who gets it.'
            -- A10-05 (decision 7, the reader's P10): a partly refunded tip whose transfer is queued
            -- holds no cancellation fee.
            when p.payee_id = me.uid and p.kind = 'tip'
              then 'This tip has not reached your payout account yet.'
            when p.payee_id = me.uid
              then 'The cancellation fee has not reached your payout account yet.'
            else 'Part of your refund has not reached your card yet.'
          end
        else 'This payment has not reached a final state yet.'
      end
      end as detail,
      2 as sort_group,
      p.created_at as sort_key
    from public.payments p
    cross join me
    where me.uid is not null
      and (p.payer_id = me.uid or p.payee_id = me.uid)
      and public.payment_unsettled_for(p, me.uid)

    union all

    -- Disputes the caller opened, or that sit on a job they are party to.
    select
      'dispute'::text as kind,
      d.job_id as ref_id,
      'Open dispute' as label,
      'A dispute on this job has to be resolved before this account can be deleted.' as detail,
      3 as sort_group,
      d.created_at as sort_key
    from public.job_disputes d
    join public.jobs dj on dj.id = d.job_id
    cross join me
    where me.uid is not null
      and (
        d.opened_by = me.uid
        or dj.client_id = me.uid
        or dj.assigned_worker_id = me.uid
      )
      and (
        d.status is null
        or d.status not in ('resolved', 'withdrawn')
      )
  ) b
  order by b.sort_group, b.sort_key desc, b.label;
$function$;

-- Live grants and comment restated; the comment gains the M3 sentence.
revoke all on function public.account_deletion_blockers() from public, anon;
grant execute on function public.account_deletion_blockers() to authenticated;
comment on function public.account_deletion_blockers() is
  'Everything still tying auth.uid() to money or to another person''s work. Empty = deletion permitted. Every status filter is an allow-list of terminal values (NOT IN), so an unclassified or newly added enum value blocks by default. Takes no parameters on purpose: a caller-supplied id would make this an oracle for other accounts. A14 (2026-10-03): partially_refunded counts as finished — it is the late-cancellation ledger''s final state — for the customer, and for the worker once the fee has left; a stripe row with transfer_cents > 0 and no transfer_ref still blocks its payee (A14 review), because the fee is still in transfers_due. production-36h S1 M3: the payment filter is payment_unsettled_for(); a stripe partially_refunded row with no release asked for (refunded in part outside the app, the rest held) blocks both sides, and one on which a refund is owed (payment_refund_owed, A10-05) blocks the customer; a held stripe row whose whole charge went to a refund that failed and was arranged another way (no refund owed) blocks nobody (A10-05); a partly refunded tip whose transfer is queued says This tip has not reached your payout account yet. S4 (20261128030000): a card dispute the bank has not closed blocks both sides whatever the status (label Card dispute: A bank is reviewing a dispute about this payment. This account can be deleted after the bank decides.); a refund owed blocks the customer whatever the status (on released, paid_out, refunded, failed or voided: Your refund for this payment has not reached your card yet.). S4b (Gemini review of S4): a partly refunded row with no release asked whose whole charge is asked back, with nothing for the payee, says Part of your refund has not reached your card yet.';

-- ---------------------------------------------------------------------------
-- 6. payment_attention, replaced from 20261116290000_money_timers.sql. Same columns and ACL
--    (restated). The changes are marked S4.
-- ---------------------------------------------------------------------------
create or replace view public.payment_attention as
  with tw as (
    -- Transfers asked for and not recorded.
    select p.*,
           exists (select 1 from public.transfers_ready r where r.id = p.id) as ready,
           public.settlement_attempt_closed(p.transfer_attempts, p.transfer_sent_attempt, p.transfer_sent_at, p.transfer_stopped_at) as closed,
           public.payment_refund_reserved_cents(p) as reserved,
           -- A2-10: the payee line by cause.
           not exists (select 1 from public.profiles pr
                        where pr.id = p.payee_id and not coalesce(pr.banned, false) and pr.deleted_at is null) as payee_gone,
           (select a.payouts_status from public.payment_accounts a where a.user_id = p.payee_id) as payouts_status,
           exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.closed_at is null) as dispute_open,
           -- M1b (A4-07): a dispute recorded as lost is a known outcome (apply_payment_event keeps lost).
           exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.status = 'lost') as dispute_lost
      from public.payments p
     where p.provider = 'stripe' and p.release_requested_at is not null
       and coalesce(p.transfer_cents, 0) > 0 and p.transfer_ref is null
  ),
  rw as (
    -- Refunds asked for and not recorded.
    select p.*,
           exists (select 1 from public.refunds_ready r where r.id = p.id) as ready,
           public.settlement_attempt_closed(p.refund_attempts, p.refund_sent_attempt, p.refund_sent_at, p.refund_stopped_at) as closed,
           public.payment_transfer_unconfirmed(p) as unconfirmed,
           exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.closed_at is null) as dispute_open,
           -- S4 (Codex P3-01): the lost card disputes, and the others with no known result (open, or
           -- closed neither won, lost nor a warning), counted as A13-01 counts them (ready_wait).
           -- S4b (Gemini claim 3): an inquiry still open has no known result either (it can still turn
           -- into a dispute; charge.dispute.updated is not stored).
           public.payment_lost_dispute_cents(p) as lost,
           (select coalesce(sum(coalesce(d.amount_cents, p.charge_amount_cents)), 0)::integer
              from public.payment_disputes d
             where d.payment_id = p.id and d.status not in ('won', 'lost')
               and (d.closed_at is null or d.status not like 'warning\_%')) as undecided
      from public.payments p
     where p.provider = 'stripe' and coalesce(p.refund_cents, 0) > 0
       and p.refund_ref is null and p.status <> 'refunded'
       -- S4: what came back counts the lost card disputes too.
       and coalesce(p.refunded_cents, 0) + public.payment_lost_dispute_cents(p) < p.refund_cents
  ),
  h as (
    select public.schedule_health() as v
  ),
  arms as (
    select tw.id as payment_id, tw.job_id, 'transfer'::text as what,
           c.v[1] as code, c.v[2] as old,
           coalesce(case when tw.closed then tw.transfer_sent_at end, tw.release_requested_at) as since,
           (tw.closed or tw.release_requested_at < now() - interval '3 days') as overdue,
           tw.transfer_cents as cents,
           case when c.v[1] in ('transfer_balance_low', 'transfer_retrying') then null else tw.last_error end as more,
           tw.id::text as ref
      from tw
      cross join lateral (select case
           -- M1b (A4-07): under a card dispute a reversal cannot be finished in the app (the worker's
           -- side is refused, a refund is not sent). The bank's block first; a lost dispute is known.
           when tw.transfer_reversed_at is not null and tw.chargeback_at is null
             then array['transfer_reversed', 'reversed at the provider: resolve_job_dispute (job payment) or resolve_tip (tip) decides']
           when tw.transfer_reversed_at is not null and tw.dispute_open
             then array['transfer_reversed_disputed', 'reversed at the provider while a card dispute is open: resolve_job_dispute (worker) and resolve_tip (send) refuse, and refunds_due sends nothing, until the bank closes it']
           when tw.transfer_reversed_at is not null and tw.dispute_lost
             then array['card_dispute_lost', 'reversed at the provider, and the card dispute was lost: the bank returned the charge to the customer']
           when tw.transfer_reversed_at is not null
             then array['card_dispute_unclear', 'card dispute open: no transfer while the card network holds the money']
           when tw.closed and tw.transfer_stopped_at is not null and tw.transfer_sent_attempt = tw.transfer_attempts
             then array['transfer_stopped', 'stopped: the last answer needs a person. Look in Stripe for metadata payment_id, then record_settlement_sent or settlement_send_reopen']
           when tw.closed
             then array['transfer_no_answer', 'no answer for 23 hours under the same key. Look in Stripe for metadata payment_id, then record_settlement_sent or settlement_send_reopen']
           -- A dispute that is closed but still blocks (neither won nor warning_closed) is not waiting for the bank.
           when tw.chargeback_at is not null
             then array[case when tw.dispute_open then 'transfer_card_dispute'
                             when tw.dispute_lost then 'card_dispute_lost'
                             else 'card_dispute_unclear' end,
                        'card dispute open: no transfer while the card network holds the money']
           when exists (select 1 from public.job_disputes d where d.job_id = tw.job_id and d.status = 'open')
             then array['transfer_issue_open', 'open issue report: resolve_job_dispute decides']
           when coalesce(tw.received_cents, tw.charge_amount_cents) <> tw.charge_amount_cents
             then array['amount_differs', 'charged a different amount than this payment: settle it by hand in Stripe']
           when tw.status not in ('held', 'partially_refunded')
             then array['status_unusual', 'payment is ' || tw.status::text || ': a person decides']
           when exists (select 1 from public.payment_transfers x where x.payment_id = tw.id and x.reversed_cents < x.amount_cents)
             then array['transfer_already_recorded', 'a transfer is already recorded for this payment']
           when tw.transfer_cents > tw.charge_amount_cents - tw.reserved
             then array['transfer_more_than_left', 'transfer is more than is left after refunds: a person decides']
           -- A2-10: who or what the payout waits for.
           -- M1b: a held tip never sent, for a worker who is gone: resolve_tip refunds it (its checks:
           -- held, no card dispute, no transfer sent or recorded, the amount charged, no refund asked).
           when not tw.ready and tw.payee_gone and tw.kind = 'tip' and tw.status = 'held'
                and coalesce(tw.refund_cents, 0) = 0
                and not coalesce(tw.transfer_sent_attempt = tw.transfer_attempts, false)
             then array['tip_payee_gone', 'the worker has no enabled payout account yet: resolve_tip(id, ''refund'') refunds the tip']
           when not tw.ready and tw.payee_gone
             then array['transfer_payee_gone', 'the worker has no enabled payout account yet']
           when not tw.ready and tw.payouts_status = 'under_review'
             then array['transfer_payout_review', 'the worker has no enabled payout account yet']
           when not tw.ready
             then array['transfer_no_payout_account', 'the worker has no enabled payout account yet']
           -- The refusal the drain sends again with a new key every run (classify.mjs DEFERRED_CODES).
           when tw.last_error like '%balance_insufficient%'
             then array['transfer_balance_low', 'retrying: ' || coalesce(tw.last_error, '')]
           else array['transfer_retrying', 'retrying: ' || coalesce(tw.last_error, '')]
         end as v) c
     -- M1b (A4-07): a ready row is listed only for a transfer try that was refused or unanswered
     -- (record_settlement_result writes 'transfer: '), never for the refund side's error or for the
     -- owner's reopen before its first try.
     where not tw.ready
        or (tw.last_error like 'transfer: %' and tw.last_error not like 'transfer: reopened %')
    union all
    -- S4 (Codex P3-01): refund_after_dispute_lost and _pending are overdue from the start and show the
    -- rest (the refund asked less what came back), as the ready_wait arm does. S4b (Gemini claim 4):
    -- refund_partly_landed shows the rest too.
    select rw.id, rw.job_id, 'refund', c.v[1], c.v[2],
           s.since,
           (rw.closed or s.since < now() - interval '3 days'
            or c.v[1] in ('refund_after_dispute_lost', 'refund_after_dispute_pending')),
           case when c.v[1] in ('refund_after_dispute_lost', 'refund_after_dispute_pending', 'refund_partly_landed')
                then rw.refund_cents - coalesce(rw.refunded_cents, 0) - rw.lost
                else rw.refund_cents end,
           case when c.v[1] = 'refund_retrying' then null else rw.last_error end,
           rw.id::text
      from rw
      cross join lateral (select case
           when rw.closed and rw.refund_stopped_at is not null and rw.refund_sent_attempt = rw.refund_attempts
             then array['refund_stopped', 'stopped: the last answer needs a person. Look in Stripe for metadata payment_id, then record_settlement_sent or settlement_send_reopen']
           when rw.closed
             then array['refund_no_answer', 'no answer for 23 hours under the same key. Look in Stripe for metadata payment_id, then record_settlement_sent or settlement_send_reopen']
           -- S4 (Codex P3-01): a card dispute lost for part of the charge, with no refund failure (those
           -- have their own lines): the rest of the refund asked, as the ready_wait arm says it for a row
           -- marked refunded before 20261128030000. Another dispute with no known result: wait for the bank.
           when rw.chargeback_at is not null and rw.lost > 0
                and not exists (select 1 from public.payment_refund_failures f where f.payment_id = rw.id)
             then array[case when rw.undecided > 0 then 'refund_after_dispute_pending' else 'refund_after_dispute_lost' end,
                        'refund asked ' || rw.refund_cents::text || ', refunded in Stripe ' || coalesce(rw.refunded_cents, 0)::text
                          || ', card disputes lost ' || rw.lost::text
                          || case when rw.undecided > 0
                                  then ', other card disputes with no known result ' || rw.undecided::text
                                       || ': the app sends nothing more; wait for the bank before any refund by hand'
                                  else ': the app sends nothing more; refund the rest by hand in Stripe after checking what the customer got back' end]
           -- S4b (Gemini claim 5): only while a dispute is open or has no known result; one known lost,
           -- with a refund failure, is refund_failed_before's below.
           when rw.chargeback_at is not null and (rw.dispute_open or rw.undecided > 0)
             then array[case when rw.dispute_open then 'refund_card_dispute' else 'card_dispute_unclear' end,
                        'card dispute open: no refund while the card network holds the money']
           -- M1c (A5-06, A4-05): before refund_partly_landed: the refunded total still counts a failed
           -- refund, so "already refunded in Stripe" can be false and the rest is not the refund asked.
           -- R5-A3: refunds_due (20261115000700) sends nothing on a row with a refund failure.
           when exists (select 1 from public.payment_refund_failures f where f.payment_id = rw.id)
             then array['refund_failed_before', 'a refund on this charge failed before: look at the refunds on this charge in Stripe first (one that the app sent can be there), check how the failed one was arranged, refund only what is still owed by hand, then record_settlement_sent']
           when coalesce(rw.refunded_cents, 0) > 0 or rw.status = 'partially_refunded'
             then array['refund_partly_landed', 'a refund already landed on this charge: finish by hand in Stripe, then record_settlement_sent']
           when coalesce(rw.received_cents, rw.charge_amount_cents) <> rw.charge_amount_cents
             then array['amount_differs', 'charged a different amount than this payment: settle it by hand in Stripe']
           when rw.status not in ('held', 'released', 'paid_out', 'voided', 'failed')
             then array['status_unusual', 'payment is ' || rw.status::text || ': a person decides']
           when rw.refund_cents > rw.charge_amount_cents
                  - (select coalesce(sum(x.amount_cents - x.reversed_cents), 0) from public.payment_transfers x where x.payment_id = rw.id)
                  - (case when rw.unconfirmed then coalesce(rw.transfer_cents, 0) else 0 end)
             then array['refund_more_than_left', 'refund is more than is left after the transfer: a person decides']
           when not rw.ready then array['refund_no_intent', 'no payment intent to refund against']
           else array['refund_retrying', 'retrying: ' || coalesce(rw.last_error, '')]
         end as v) c
      -- A2-11: a start that only the moves named in SINCE above change; updated_at (moved by every started try, settlement_send_begin, and every write-back) only where the row has none.
      cross join lateral (select case c.v[1]
           when 'refund_stopped' then coalesce(rw.refund_sent_at, rw.updated_at)
           when 'refund_no_answer' then coalesce(rw.refund_sent_at, rw.updated_at)
           when 'refund_card_dispute' then rw.chargeback_at
           when 'card_dispute_unclear' then rw.chargeback_at
           -- S4: the first lost dispute's close, as the ready_wait arm.
           when 'refund_after_dispute_lost'
             then (select min(d.closed_at) from public.payment_disputes d where d.payment_id = rw.id and d.status = 'lost')
           when 'refund_after_dispute_pending'
             then (select min(d.closed_at) from public.payment_disputes d where d.payment_id = rw.id and d.status = 'lost')
           when 'refund_partly_landed'
             then coalesce((select min(e.received_at) from public.payment_events e
                             where e.payment_id = rw.id and e.type = 'charge.refunded'), rw.updated_at)
           when 'amount_differs' then coalesce(rw.held_at, rw.updated_at)
           when 'refund_failed_before'
             then coalesce((select min(f.failed_at) from public.payment_refund_failures f where f.payment_id = rw.id), rw.updated_at)
           else rw.updated_at
         end as since) s
     -- M1b (A4-07): as for transfers, only the refund side's own error ('refund: ').
     where not rw.ready
        or (rw.last_error like 'refund: %' and rw.last_error not like 'refund: reopened %')
    union all
    -- A refund sent and not yet confirmed by charge.refunded (F2: and not failed). R7-A2: until the
    -- refunded total covers the refund asked. A2-11: dated from the attempt's first send.
    select p.id, p.job_id, 'refund', 'refund_unconfirmed', 'refund sent, not yet confirmed by charge.refunded',
           coalesce(p.refund_sent_at, p.updated_at), coalesce(p.refund_sent_at, p.updated_at) < now() - interval '1 day',
           p.refund_cents, p.refund_ref, p.refund_ref
      from public.payments p
     where p.provider = 'stripe' and p.refund_ref is not null and p.status <> 'refunded'
       -- S4: what came back counts the lost card disputes too.
       and coalesce(p.refunded_cents, 0) + public.payment_lost_dispute_cents(p) < p.refund_cents
       and not exists (select 1 from public.payment_refund_failures f where f.refund_ref = p.refund_ref)
    union all
    -- F2, A2-04: ONE line per payment for the refunds the provider failed and nobody arranged yet
    -- (resolve_refund_failure arranges them all at once). cents: their sum, never more than the
    -- charge, null when one amount is unknown. A card dispute on the charge gets its own sentence,
    -- and so do two or more failures (the sum can count one refund tried twice).
    select f.payment_id, p.job_id, 'refund',
           -- M1c (A5-06): the bank's finish only while a dispute is open; a lost one is known.
           case when p.chargeback_at is not null
                 and exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.closed_at is null)
                  then 'refund_failed_disputed'
                when p.chargeback_at is not null
                 and exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.status = 'lost')
                  then 'refund_failed_dispute_lost'
                when p.chargeback_at is not null then 'refund_failed_dispute_unclear'
                when f.n > 1 then 'refund_failed_several'
                else 'refund_failed' end,
           f.list || '. Record how it was arranged with resolve_refund_failure(payment id, note); it moves no money, so use it also when the refund was already settled another way',
           f.first_failed, true,
           case when f.unknown = 0 then least(f.total, p.charge_amount_cents)::integer end,
           p.last_error, p.id::text
      from (select g.payment_id,
                   string_agg('refund ' || g.refund_ref || ' failed at the provider ('
                                || coalesce(g.failure_reason, 'no reason given') || '), '
                                || coalesce(g.amount_cents::text || ' cents', 'amount unknown'),
                              '; ' order by g.failed_at, g.refund_ref) as list,
                   min(g.failed_at) as first_failed,
                   sum(g.amount_cents) as total,
                   count(*) - count(g.amount_cents) as unknown,
                   count(*) as n
              from public.payment_refund_failures g
             where g.arranged_at is null
             group by g.payment_id) f
      join public.payments p on p.id = f.payment_id
    union all
    -- More left the platform than came in (or a failed refund is still counted: M1b). No start of its own: updated_at.
    select m.payment_id, m.job_id, 'payment', 'money_short',
           'money short: more went out than is left on the charge (for example a card dispute lost after the transfer). Recover it by hand in Stripe',
           p.updated_at, true, m.short_cents,
           'received ' || m.received_cents || ', refunded ' || m.refunded_cents || ', card dispute ' || m.chargeback_cents || ', transferred ' || m.transferred_cents,
           p.id::text
      from public.payment_money m join public.payments p on p.id = m.payment_id
     where m.short_cents > 0
    union all
    -- A transfer reversed in part: money is still with the worker.
    select x.payment_id, p.job_id, 'transfer', 'transfer_partly_reversed',
           'transfer ' || x.transfer_ref || ' was reversed in part: a person decides',
           x.updated_at, false, x.reversed_cents, p.last_error, x.transfer_ref
      from public.payment_transfers x join public.payments p on p.id = x.payment_id
     where x.reversed_cents > 0 and x.reversed_cents < x.amount_cents
    union all
    -- A charge for another amount, on a row that asks for nothing yet. A2-11: dated from the charge.
    select p.id, p.job_id, 'payment', 'amount_differs', 'charged a different amount than this payment: settle it by hand in Stripe',
           coalesce(p.held_at, p.updated_at), false, p.received_cents, p.last_error, p.id::text
      from public.payments p
     where p.provider = 'stripe' and p.received_cents is not null and p.received_cents <> p.charge_amount_cents
       and not (p.release_requested_at is not null and coalesce(p.transfer_cents, 0) > 0 and p.transfer_ref is null)
       -- S4: the refund arm's own test (the lost card disputes count as come back).
       and not (coalesce(p.refund_cents, 0) > 0 and p.refund_ref is null and p.status <> 'refunded'
                and coalesce(p.refunded_cents, 0) + public.payment_lost_dispute_cents(p) < p.refund_cents)
    union all
    -- A card dispute still holding the money, on a row that asks for nothing yet.
    -- S4 (Codex P3-01): a dispute lost for part of the charge leaves the payment as it was (no longer
    -- refunded), so a lost dispute is named here too, as the transfer arm names it.
    select p.id, p.job_id, 'payment',
           case when exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.closed_at is null)
                then 'card_dispute_open'
                when exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.status = 'lost')
                then 'card_dispute_lost'
                else 'card_dispute_unclear' end,
           'card dispute still open or closed without proof the money stayed: a person decides',
           p.chargeback_at, p.chargeback_at < now() - interval '30 days', p.chargeback_cents, p.last_error,
           coalesce(p.chargeback_ref, p.id::text)
      from public.payments p
     where p.provider = 'stripe' and p.chargeback_at is not null and p.status <> 'refunded'
       and not (p.release_requested_at is not null and coalesce(p.transfer_cents, 0) > 0 and p.transfer_ref is null)
       -- S4: the refund arm's own test (the lost card disputes count as come back).
       and not (coalesce(p.refund_cents, 0) > 0 and p.refund_ref is null
                and coalesce(p.refunded_cents, 0) + public.payment_lost_dispute_cents(p) < p.refund_cents)
       -- S4b (Gemini claim 7): while the payment is still held, or a dispute is open or has no known
       -- result; a released, paid out, voided or failed payment whose disputes are all won or lost has
       -- nothing left here (money_short names a loss after the payout).
       and (p.status in ('held', 'partially_refunded')
            or exists (select 1 from public.payment_disputes d
                        where d.payment_id = p.id and d.status not in ('won', 'lost')
                          and (d.closed_at is null or d.status not like 'warning\_%')))
    union all
    -- A held job payment on a job that never ends: still assigned or in_progress more than 7 days
    -- after its arrival window (after the hire when it has no date). The 7 days are the fallback
    -- release clock's. Nothing moves this money by itself; nothing here moves it either.
    select p.id, p.job_id, 'payment', 'job_stuck',
           'job still ' || j.status::text || ' more than 7 days after its date (or its hire): the money stays held until a person decides',
           s.since + interval '7 days', true, p.charge_amount_cents, p.last_error, p.id::text
      from public.payments p
      join public.jobs j on j.id = p.job_id
      cross join lateral (
        select coalesce(
                 (j.scheduled_date::timestamp + make_interval(hours => coalesce(j.arrival_end_hour, 24)::int))
                   at time zone 'America/New_York',
                 (select a.accepted_at from public.job_agreements a where a.job_id = j.id),
                 p.held_at,
                 p.created_at) as since
      ) s
     where p.provider = 'stripe' and p.kind = 'job_payment' and p.status = 'held'
       and j.status in ('assigned', 'in_progress')
       and s.since < now() - interval '7 days'
    union all
    -- R6 (new): a held job payment on a cancelled job, directed nowhere, with no open issue report
    -- (an open one has its own line). resolve_job_dispute refunds it (customer only, 20261115000000).
    -- Dated from the cancellation; ban_user does not stamp cancelled_at, so then from the funding.
    select p.id, p.job_id, 'payment', 'job_closed_money_held',
           'job cancelled with its payment still held and directed nowhere: resolve_job_dispute (customer) refunds it; paying the worker has no function',
           coalesce(j.cancelled_at, p.held_at, p.updated_at), true, p.charge_amount_cents, p.last_error, p.id::text
      from public.payments p
      join public.jobs j on j.id = p.job_id
     where p.provider = 'stripe' and p.kind = 'job_payment' and p.status = 'held'
       and j.status = 'cancelled'
       and coalesce(p.refund_cents, 0) = 0 and coalesce(p.transfer_cents, 0) = 0
       and p.release_requested_at is null
       and not exists (select 1 from public.job_disputes d where d.job_id = j.id and d.status = 'open')
    union all
    -- New (A2-09): a charge refunded in part outside the app while nothing else is asked. The rest
    -- is held, and no release or refund takes a partially_refunded row by itself.
    select p.id, p.job_id, 'payment', 'refund_outside_app',
           'refunded in part outside the app (charge.refunded) while nothing was asked: the rest stays held until a person decides',
           coalesce((select min(e.received_at) from public.payment_events e
                      where e.payment_id = p.id and e.type = 'charge.refunded'), p.updated_at),
           -- S4b (Gemini claim 4): the rest and the test count the lost card disputes too (the test is
           -- again the refund arm's own, turned round).
           true, greatest(p.charge_amount_cents - coalesce(p.refunded_cents, 0) - public.payment_lost_dispute_cents(p), 0),
           p.last_error, p.id::text
      from public.payments p
     where p.provider = 'stripe' and p.status = 'partially_refunded'
       and p.release_requested_at is null and coalesce(p.transfer_cents, 0) = 0
       and coalesce(p.refunded_cents, 0) + public.payment_lost_dispute_cents(p) >= coalesce(p.refund_cents, 0)
       and not exists (select 1 from public.job_disputes d where d.job_id = p.job_id and d.status = 'open')
    union all
    -- New (A2-09, reading e): an intent cancel stamped final (record_intent_cancel stores no answer:
    -- a refusal looks like a success), and no payment_intent.canceled applied 1 hour later.
    select p.id, p.job_id, 'payment', 'cancel_unconfirmed',
           'intent ' || p.provider_ref || ' cancel answered final, but no payment_intent.canceled was applied: look it up in Stripe',
           p.intent_cancel_at, true, p.charge_amount_cents, p.last_error, p.provider_ref
      from public.payments p
     where p.provider = 'stripe' and p.status = 'voided' and p.provider_ref is not null
       and p.held_at is null and p.received_cents is null
       and coalesce(p.refund_cents, 0) = 0 and coalesce(p.refunded_cents, 0) = 0
       and p.intent_cancel_at < now() - interval '1 hour'
       and not exists (select 1 from public.payment_events e
                        where e.payment_id = p.id and e.type = 'payment_intent.canceled' and e.processed_at is not null)
    union all
    -- Open issue reports (in-app job disputes): overdue after 2 business days. A no-show claim is
    -- the worker's (cancel_job customer_no_show); the customer's own reasons, no_show included, are issue_open.
    select d.payment_id, d.job_id, 'issue report',
           case when d.reason = 'no_show' and coalesce(d.opened_by <> j.client_id, false) then 'issue_no_show' else 'issue_open' end,
           'open issue report: resolve_job_dispute decides',
           d.created_at,
           (select count(*) from generate_series((d.created_at at time zone 'America/New_York')::date + 1,
                                                 (now() at time zone 'America/New_York')::date, interval '1 day') g
             where extract(isodow from g) < 6) > 2,
           null::integer, d.reason::text, d.id::text
      from public.job_disputes d
      left join public.jobs j on j.id = d.job_id
     where d.status = 'open'
    union all
    -- Webhook events that could not be applied; F7: also one stored and never applied, after 1 hour.
    select e.payment_id, null::uuid, 'event', 'event_failed',
           'webhook event ' || e.type || ' could not be applied: fix and re-run apply_payment_event(''' || e.id || ''')',
           e.received_at, e.attempts >= 5, null::integer, e.error, e.id
      from public.payment_events e
     where e.processed_at is null and (e.attempts > 0 or e.received_at < now() - interval '1 hour')
    union all
    -- System lines (new). No payment. A timer missing or a setting absent has no start (since null).
    -- M1b (A4-10): ref names the source: cron:<job> for pg_cron, task:<name> for a task's own
    -- report (timer_runs), vault:<secret> for a setting; one name from two sources is two lines.
    select null::uuid, null::uuid, 'system', 'timer_missing',
           'timer ' || m.name || ' is missing, inactive or changed: install_schedules()',
           null::timestamptz, true, null::integer, null::text, 'cron:' || m.name
      from h cross join lateral jsonb_array_elements_text(h.v -> 'missing') m(name)
    union all
    -- A pg_cron timer whose last run failed. cron keeps no failure start, so since is null (the last
    -- start, which every run moves, is in detail).
    select null::uuid, null::uuid, 'system', 'timer_failed',
           'timer ' || (t.e ->> 'jobname') || ': its last run failed (cron.job_run_details)',
           null::timestamptz, true, null::integer, 'last start ' || coalesce(t.e ->> 'last_start', 'unknown'), 'cron:' || (t.e ->> 'jobname')
      from h cross join lateral jsonb_array_elements(h.v -> 'timers') t(e)
     where t.e ->> 'last_status' = 'failed'
    union all
    -- A task that reports itself (timer_runs) and fails: since its first failure.
    select null::uuid, null::uuid, 'system', 'timer_failed',
           'task ' || r.name || ' failed (timer_runs)',
           r.failing_since, true, null::integer, r.error, 'task:' || r.name
      from public.timer_runs r
     where r.failing_since is not null
    union all
    -- A task that reports itself and has not finished a good run within stale_after.
    select null::uuid, null::uuid, 'system', 'timer_late',
           'task ' || r.name || ': no good run for ' || r.stale_after::text || ' (timer_runs)',
           r.ok_at + r.stale_after, true, null::integer, r.error, 'task:' || r.name
      from public.timer_runs r
     where r.failing_since is null and r.ok_at < now() - r.stale_after
    union all
    select null::uuid, null::uuid, 'system', 'vault_missing',
           'Vault secret ' || vn.name || ' is missing',
           null::timestamptz, true, null::integer, null::text, 'vault:' || vn.name
      from h cross join lateral jsonb_array_elements_text(h.v -> 'vault_missing') vn(name)
    union all
    -- Pushes due for more than 15 minutes and not sent (the drain runs every minute).
    select null::uuid, null::uuid, 'system', 'push_stuck',
           'notification_outbox: pending rows due for more than 15 minutes',
           n.since, true, null::integer, n.waiting || ' waiting', 'notification_outbox'
      from (select count(*) as waiting, min(coalesce(o.send_after, o.created_at)) as since
              from public.notification_outbox o
             where o.status = 'pending' and coalesce(o.send_after, o.created_at) < now() - interval '15 minutes') n
     where n.waiting > 0
    union all
    -- M2-1: the arms added after attention_plain (payment_attention_more).
    select m.payment_id, m.job_id, m.what, m.code, m.old, m.since, m.overdue, m.cents, m.more, m.ref
      from public.payment_attention_more() m
  )
  select a.payment_id, a.job_id, a.what,
         coalesce(s.reason, 'This needs a person. Ask your developer.') as reason,
         a.since, a.overdue, a.cents,
         concat_ws(' | ', a.old, a.more) as detail,
         a.code, a.ref,
         coalesce(s.finish, 'developer') as finish
    from arms a
    left join public.payment_attention_codes() s on s.code = a.code;
revoke all on table public.payment_attention from public, anon, authenticated, service_role;
grant select on table public.payment_attention to service_role;
comment on view public.payment_attention is
  'Money rule 4, the owner''s one query: select * from public.payment_attention order by since; Every payment the system will not move by itself, and every automatic task that needs a person, one line per reason. reason: the plain sentence of code (payment_attention_codes); detail: the technical text for a developer; code: a key that does not change for one kind of line; ref: the id of the thing the line is about (the payment, a refund, a transfer, a dispute, an event, cron:<job>, task:<name> or vault:<secret>); finish: app, stripe, bank, worker, wait or developer. Lines: transfers and refunds asked for and not ready (stopped, 23 hours without an answer, a reversal park, a card dispute, an issue report, another amount, a status, more than is left, the payee gone, Stripe reviewing the payee, no payout account, a low balance, no payment intent), rows retrying with an error, refunds sent and not confirmed, one line per payment for the refunds the provider failed until resolve_refund_failure records how they were arranged, money short, partial reversals, card disputes still open, lost or closed unclear, a reversal under an open card dispute, a tip for a worker who is gone, held job payments on jobs still assigned or in_progress 7 days after their date (or hire), held job payments on cancelled jobs directed nowhere (attention_plain), a charge refunded in part outside the app with the rest held, an intent cancel never confirmed after 1 hour, open issue reports (overdue after 2 business days, America/New_York), webhook events that could not be applied or were never applied after 1 hour, and the system lines (a timer missing or failing, a task late, a Vault secret missing, pushes stuck for 15 minutes), and (money_timers, payment_attention_more) a task expected and never reported. service_role only. S4 (20261128030000): every test of a refunded total below the refund asked counts the lost card disputes too (payment_lost_dispute_cents); a refund asked under a dispute lost for part of the charge is refund_after_dispute_lost (refund_after_dispute_pending while another dispute has no known result), overdue, for the refund asked less what came back, since the first lost close; a payment asking nothing with a lost dispute is card_dispute_lost. S4b (Gemini review of S4): an inquiry still open has no known result (refund_after_dispute_pending); a refund asked under a dispute known lost, with a refund failure, is refund_failed_before; refund_partly_landed and refund_outside_app show the rest less the lost disputes too; a card dispute line stays only while the payment is held or partially refunded, or a dispute is open or has no known result.';

-- ---------------------------------------------------------------------------
-- 7. refund_on_no_show_withdrawn(), replaced from 20261108000000_lean_v1.sql. Same signature,
--    attributes, ACL and trigger. The change is marked S4.
-- ---------------------------------------------------------------------------
create or replace function public.refund_on_no_show_withdrawn() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_job public.jobs;
  v_payment public.payments;
begin
  select * into v_job from public.jobs where id = new.job_id for update;
  if not found or v_job.status <> 'cancelled' or v_job.cancel_reason is distinct from 'customer_no_show' then
    return new;
  end if;
  select * into v_payment from public.payments
   where job_id = new.job_id and kind = 'job_payment' and status not in ('failed', 'voided') for update;
  -- S4 (Codex P2-11): a refund made by hand outside the app makes the row partially_refunded, and
  -- charge.refunded writes refund_cents as what landed; only a refund the app asked (more than landed)
  -- stops the full refund now. A held row has nothing refunded, so for it nothing changes.
  -- S4b (Gemini claim 13): nor a refund recorded (record_settlement_sent: refund_ref) or asked with a
  -- reason; the row keeps it, and the rest is refund_outside_app's.
  if not found or v_payment.status not in ('held', 'partially_refunded')
     or coalesce(v_payment.refund_cents, 0) > coalesce(v_payment.refunded_cents, 0)
     or coalesce(v_payment.transfer_cents, 0) > 0
     or v_payment.refund_ref is not null or v_payment.refund_reason is not null then
    return new;
  end if;
  update public.payments
     set refund_cents = v_payment.charge_amount_cents, transfer_cents = 0, refund_reason = 'no_show_withdrawn',
         updated_at = now()
   where id = v_payment.id;
  return new;
end $$;
revoke all on function public.refund_on_no_show_withdrawn() from public, anon, authenticated;
comment on function public.refund_on_no_show_withdrawn() is
  'The trigger job_disputes_refund_on_withdrawn: a withdrawn no-show claim (job cancelled customer_no_show) asks the whole charge back to the customer, no person needed, unless the app already asked a refund or a transfer. S4 (20261128030000): also after a refund made by hand outside the app (partially_refunded, refund_cents no more than the refunded total); the rest is then the owner''s line refund_partly_landed. S4b (Gemini review of S4): not when a refund is recorded (refund_ref) or was asked with a reason (refund_reason).';

-- ---------------------------------------------------------------------------
-- 8. notify_attention_admins(), replaced from 20261116420000_admin_attention.sql. Same signature,
--    attributes and ACL (restated). The change is marked S4.
-- ---------------------------------------------------------------------------
create or replace function public.notify_attention_admins()
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_now     timestamptz := now();
  v_keys    text[];
  v_reasons text[];
  v_seen    public.admin_attention_seen;
  v_told    integer := 0;
  v_more    integer := 0;
  v_summed  text[] := '{}';
  v_admins  boolean;
  i         integer;
begin
  -- One run at a time.
  perform pg_advisory_xact_lock(hashtext('brazos-admin-attention'));

  -- The lines that are told: finish app, stripe or developer (the cleanup line is stripe), oldest first.
  -- S4 (Codex P2-07): and each card dispute the bank has not closed, once, whatever line its payment
  -- is on (its lines have finish bank, never told). The key holds no Stripe id. S4b (Gemini claim 12):
  -- the card disputes first, so the 5 notices of a run always reach them (Stripe's answer has a due date).
  select coalesce(array_agg(t.key order by (t.key like 'card\_dispute\_new:%') desc, t.since, t.key), '{}'::text[]),
         coalesce(array_agg(t.reason order by (t.key like 'card\_dispute\_new:%') desc, t.since, t.key), '{}'::text[])
    into v_keys, v_reasons
    from (select l.key, l.reason, l.since
            from public.admin_attention_lines() l
           where l.finish in ('app', 'stripe', 'developer')
          union all
          select 'card_dispute_new:' || md5(d.dispute_ref),
                 'A customer disputed a card charge with their bank. Answer the dispute in Stripe before the due date Stripe shows.',
                 d.opened_at
            from public.payment_disputes d
           where d.closed_at is null) t;

  -- A line that is no longer on the list: its episode ends.
  update public.admin_attention_seen s
     set gone_at = v_now
   where s.gone_at is null and s.key <> all (v_keys);

  -- A line on the list: new (episode 1), back after it left (the next episode), or still there.
  insert into public.admin_attention_seen as s (key, first_seen, last_seen, episode, episode_at)
  select k.key, v_now, v_now, 1, v_now from unnest(v_keys) as k(key)
  on conflict (key) do update
     set last_seen  = v_now,
         episode    = s.episode + case when s.gone_at is not null then 1 else 0 end,
         episode_at = case when s.gone_at is not null then v_now else s.episode_at end,
         gone_at    = null;

  -- One notice per episode, never a second within 24 hours for the same line; the 5 oldest owed
  -- lines each get their own, the rest are counted into one summary. O1-06: with no active admin
  -- (notify_admins' recipients) nothing is told, so no line is marked told; it stays owed.
  v_admins := exists (select 1 from public.profiles p
                       where coalesce(p.is_admin, false) and not coalesce(p.banned, false) and p.deleted_at is null);
  for i in 1 .. coalesce(array_length(v_keys, 1), 0) loop
    exit when not v_admins;
    select * into v_seen from public.admin_attention_seen s where s.key = v_keys[i];
    if v_seen.notified_episode is distinct from v_seen.episode
       and (v_seen.notified_at is null or v_seen.notified_at <= v_now - interval '24 hours') then
      if v_told < 5 then
        perform public.notify_admins('admin_attention', 'Brazos needs you', v_reasons[i],
                                     jsonb_build_object('screen', 'ProfileMain', 'key', v_keys[i]),
                                     'attention:' || v_keys[i] || ':' || v_seen.episode::text);
        v_told := v_told + 1;
      else
        v_more := v_more + 1;
        v_summed := v_summed || (v_keys[i] || ':' || v_seen.episode::text);
      end if;
      update public.admin_attention_seen
         set notified_episode = v_seen.episode, notified_at = v_now
       where key = v_keys[i];
    end if;
  end loop;
  if v_more > 0 then
    perform public.notify_admins('admin_attention', 'Brazos needs you',
                                 case when v_more = 1 then '1 more item on your list needs you.'
                                      else v_more::text || ' more items on your list need you.' end,
                                 jsonb_build_object('screen', 'ProfileMain'),
                                 'attention_summary:' || md5(array_to_string(v_summed, ',')));
  end if;

  perform public.report_timer_run('brazos-admin-attention', interval '40 minutes');
  return v_told + v_more;
end;
$function$;
revoke all on function public.notify_attention_admins() from public, anon, authenticated;
comment on function public.notify_attention_admins() is
  'O1: the notice timer (cron brazos-admin-attention, every 10 minutes). Lines with finish app, stripe or developer (the cleanup line is stripe) are told to every active admin (notify_admins, type admin_attention, category jobs, no actor) once per episode (admin_attention_seen: new, or back after it left), never twice within 24 hours for the same line. The 5 oldest owed lines each get a notice (title ''Brazos needs you'', body the line''s plain sentence, data {screen ProfileMain, key}, dedupe attention:<key>:<episode>); the rest one summary (''<n> more items on your list need you.'', or ''1 more item on your list needs you.''; data {screen ProfileMain}; dedupe attention_summary:md5 of the summed keys and episodes). A run while no active admin exists tells nothing and marks no line as told (O1-06). Never a contact, name, amount or Stripe id. Returns the lines told; ends with report_timer_run(''brazos-admin-attention'', 40 minutes). No client may call it. S4 (20261128030000, Codex P2-07): each card dispute the bank has not closed (payment_disputes.closed_at null) is told the same way, once while it stays open (key card_dispute_new:<md5 of the dispute id>, since its opened_at), with the sentence ''A customer disputed a card charge with their bank. Answer the dispute in Stripe before the due date Stripe shows.''; the bank lines themselves are still not told. S4b (Gemini review of S4): those disputes come first in a run, before the oldest lines, so they are never counted into the summary while 5 notices remain.';

commit;
