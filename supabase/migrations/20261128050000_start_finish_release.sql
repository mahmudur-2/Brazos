-- start_finish_release — night run 2026-11-28, S6. A job's start, its completion and the release of its
-- money are real facts, each recorded once by the person who has the right, in the right order, and
-- each party's screen says exactly that fact. Proof: supabase/tests/511_start_finish_release.sql.
--
-- ROOT A. ONLY THE PERSON WITH THE RIGHT LETS THE MONEY GO.
--   WHAT WAS WRONG. A customer suspended after the work was marked complete and before approving it
--   cannot sign in to approve or report an issue (require_active_caller), and the skipped completion
--   notice still counted as told: the automatic approval paid the worker while the customer could not
--   object.
--   A1. NEW customer_suspended_hold(jobs, payments): the one definition: a completed job whose job
--       payment is held and directed nowhere (no refund, no transfer, no release asked) and whose
--       customer is suspended (profiles.banned). Owner only.
--   A2. auto_approval_deadline(job), restated from 20261116200000_release_clock.sql: null while that
--       hold holds, so neither the sweep nor release_due_at counts down for it. The rest verbatim.
--   A3. payment_attention_more(), restated from 20261116300400_ready_wait.sql: a new arm,
--       customer_suspended_held (no open issue report: that one has its own line), since the
--       completion; payout_not_automatic leaves those rows out (they have the new line). The rest verbatim,
--       except S4b (Gemini review of S4, claim 3): refund_after_dispute_lost's arm counts an inquiry
--       still open as a dispute with no known result (refund_after_dispute_pending), as
--       20261128030000's payment_attention does.
--   A4. payment_attention_codes(), restated from 20261116420000_admin_attention.sql: one code added,
--       finish app.
--   A5. resolve_job_dispute(job, side, note), restated from 20261115000000_transfer_in_flight.sql, and
--       admin_issue_options(job, admin), restated from 20261128040000_admin_decision_exact.sql: such a
--       payment is something to resolve, through the completed job's own branch (worker: the normal
--       release; customer: the whole charge refunded). The rest verbatim, except S6b (Gemini review):
--       resolve's no-show worker branch refuses under an open card dispute, as its other worker
--       branches do; the options offer no worker side when a refund failure is recorded.
--   A6. admin_attention() and admin_decide_line(job, key, side), restated from
--       20261128040000_admin_decision_exact.sql: customer_suspended_held is a deciding code. The rest
--       verbatim.
--   A7. stamp_completion_told(), restated from 20261116200000_release_clock.sql: a notice to a customer
--       who is not active (skipped by claim_notification_batch) does not count as told.
--
-- Additive under scripts/staging-scan.sh: no DROP, no top-level UPDATE or DELETE, no DO block.

begin;

-- ---------------------------------------------------------------------------
-- A1. The hold.
-- ---------------------------------------------------------------------------
create or replace function public.customer_suspended_hold(p_job public.jobs, p_payment public.payments)
returns boolean
language sql
stable
set search_path = public, pg_temp
as $fn$
  select coalesce(p_job.status = 'completed'
                  and p_payment.kind = 'job_payment' and p_payment.status = 'held'
                  and coalesce(p_payment.refund_cents, 0) = 0 and coalesce(p_payment.transfer_cents, 0) = 0
                  and p_payment.release_requested_at is null
                  and exists (select 1 from public.profiles pr
                               where pr.id = p_job.client_id and coalesce(pr.banned, false)),
                  false)
$fn$;
revoke all on function public.customer_suspended_hold(public.jobs, public.payments) from public, anon, authenticated, service_role;
comment on function public.customer_suspended_hold(public.jobs, public.payments) is
  'S6 (root A): true when the job is completed, its job payment is held and directed nowhere (no refund, no transfer, no release asked) and its customer is suspended (profiles.banned): the customer can neither approve nor report, so no clock releases it and an admin decides it (customer_suspended_held). Read by auto_approval_deadline, payment_attention_more, resolve_job_dispute and admin_issue_options. Owner only.';

-- ---------------------------------------------------------------------------
-- A2. The rule: no deadline while the customer is suspended.
-- ---------------------------------------------------------------------------
create or replace function public.auto_approval_deadline(p_job_id uuid) returns timestamptz
language sql stable security invoker
set search_path = public, pg_temp
as $fn$
  select least(j.completion_told_at + interval '72 hours',
               j.completed_at + interval '168 hours')
    from public.jobs j
    join public.payments p
      on p.job_id = j.id and p.kind = 'job_payment' and p.status = 'held'
   where j.id = p_job_id
     and j.status = 'completed'
     and j.completed_at is not null
     and p.provider = 'stripe'
     and p.release_requested_at is null
     and p.chargeback_at is null
     and coalesce(p.refund_cents, 0) = 0
     -- A7-08: the release the sweep writes must be one transfers_due pays (its reservation, shared:
     -- a recorded failed refund reserves the whole charge).
     and p.amount_cents - p.platform_fee_cents <= p.charge_amount_cents - public.payment_refund_reserved_cents(p)
     and p.transfer_reversed_at is null
     and not exists (select 1 from public.job_disputes d
                      where d.job_id = j.id and d.status = 'open')
     -- S6 (root A): a customer suspended before approving can neither approve nor report.
     and not public.customer_suspended_hold(j, p)
$fn$;
revoke all on function public.auto_approval_deadline(uuid) from public, anon, authenticated, service_role;
comment on function public.auto_approval_deadline(uuid) is
  'THE automatic approval deadline (Terms 146-150): the earlier of completion_told_at + 72 hours and completed_at + 168 hours. Null when automatic approval cannot happen: not completed, no held stripe job payment, release already requested, a card dispute, a refund or a reversed transfer recorded, an open issue report, or a refund reservation that leaves the transfer above what transfers_due pays (payment_refund_reserved_cents; A7-08: a recorded failed refund reserves the whole charge). S6: and null while customer_suspended_hold holds (an admin decides it). auto_release_due_payments() and release_due_at() both read it; nothing else restates it. Owner only.';

-- ---------------------------------------------------------------------------
-- A3. The owner's list: the new line.
-- ---------------------------------------------------------------------------
create or replace function public.payment_attention_more()
returns table (payment_id uuid, job_id uuid, what text, code text, old text, since timestamptz,
               overdue boolean, cents integer, more text, ref text)
language sql stable security definer
set search_path = public, pg_temp
as $fn$
  -- A4-09 (i): a task expected since expected_from that never reported (no good run, no failure).
  select null::uuid, null::uuid, 'system'::text, 'timer_late'::text,
         'task ' || r.name || ': never reported since ' || r.expected_from::text || ' (timer_runs)',
         r.expected_from + r.stale_after, true, null::integer, null::text, 'task:' || r.name
    from public.timer_runs r
   where r.ok_at is null and r.failing_since is null
     and r.expected_from is not null and r.expected_from < now() - r.stale_after
  union all
  -- M2-2 (R-F): a cancel the queue still offers, unproven for more than 1 day since its first
  -- unproven answer.
  select p.id, p.job_id, 'payment'::text, 'cancel_unconfirmed'::text,
         'intent ' || p.provider_ref || ': cancel not proven 1 day after the first answer (' || c.first_tried_at::text
           || '); last answer ' || c.checked_at::text || ': ' || c.answer || ' (payment_intent_checks)',
         c.first_tried_at + interval '1 day', true, p.charge_amount_cents, p.last_error, p.provider_ref
    from public.intents_to_cancel q
    join public.payments p on p.id = q.id
    join public.payment_intent_checks c on c.payment_id = q.id
   where c.first_tried_at < now() - interval '1 day'
  union all
  -- A5 point 12 (money_not_moving), A9 PART 2 b: a held job payment that the automatic approval must
  -- pay (the lifecycle's own eligibility: auto_approval_deadline is not null) and did not, more than
  -- 169 hours after the job's completion (it pays at the latest 168 hours after completion; 1 hour
  -- more for its 10-minute timer). Its own deadline: completed_at + 169 hours.
  select p.id, p.job_id, 'payment'::text, 'money_not_moving'::text,
         'job completed ' || j.completed_at::text
           || ': payment still held and no release asked 169 hours later (the automatic approval pays by 168 hours)',
         j.completed_at + interval '169 hours', true, p.charge_amount_cents, p.last_error, p.id::text
    from public.payments p
    join public.jobs j on j.id = p.job_id
   where p.kind = 'job_payment' and p.status = 'held'
     and j.completed_at < now() - interval '169 hours'
     and public.auto_approval_deadline(j.id) is not null
  union all
  -- A9 PART 2 b (2), payout_not_automatic: the rows money_not_moving leaves out because the automatic
  -- approval refuses them (auto_approval_deadline is null) while no other line explains the hold: a
  -- held stripe job payment, completed more than 169 hours ago, nothing asked, no card dispute, no
  -- reversal park, no open issue report. With these exclusions the one clause of
  -- auto_approval_deadline left (20261116200000_release_clock.sql:149) is the reservation: a recorded
  -- refund failure, arranged or not, reserves the whole charge (payment_refund_reserved_cents), so the
  -- payout never fits. Since: the completion time.
  select p.id, p.job_id, 'payment'::text, 'payout_not_automatic'::text,
         'job completed ' || j.completed_at::text
           || ': payment still held and no release asked 169 hours later; the automatic approval does not ask for it ('
           || case when exists (select 1 from public.payment_refund_failures f where f.payment_id = p.id)
                   then 'a refund of this charge failed before: payment_refund_reserved_cents reserves the whole charge'
                   else 'auto_approval_deadline is null' end || ')',
         j.completed_at, true, p.charge_amount_cents, p.last_error, p.id::text
    from public.payments p
    join public.jobs j on j.id = p.job_id
   where p.provider = 'stripe' and p.kind = 'job_payment' and p.status = 'held'
     and j.status = 'completed'
     and j.completed_at < now() - interval '169 hours'
     and p.release_requested_at is null and coalesce(p.refund_cents, 0) = 0
     and p.chargeback_at is null and p.transfer_reversed_at is null
     and not exists (select 1 from public.job_disputes d where d.job_id = j.id and d.status = 'open')
     and public.auto_approval_deadline(j.id) is null
     -- S6 (root A): a suspended customer's payment has its own line, customer_suspended_held.
     and not public.customer_suspended_hold(j, p)
  union all
  -- S6 (root A), customer_suspended_held: a completed job whose customer was suspended before
  -- approving, its payment held and directed nowhere (customer_suspended_hold), with no open issue
  -- report (that one has its own line). Nothing releases it by itself; an admin decides it in the app
  -- (admin_decide_line). Since: the completion time.
  select p.id, p.job_id, 'payment'::text, 'customer_suspended_held'::text,
         'job completed ' || j.completed_at::text
           || ': its customer is suspended, so the payment stays held until an admin decides (admin_decide_line)',
         j.completed_at, true, p.charge_amount_cents, p.last_error, p.id::text
    from public.payments p
    join public.jobs j on j.id = p.job_id
   where p.provider = 'stripe' and p.kind = 'job_payment' and p.status = 'held'
     and public.customer_suspended_hold(j, p)
     and not exists (select 1 from public.job_disputes d where d.job_id = j.id and d.status = 'open')
  union all
  -- A5-04 (iv): a transfer or refund that has been ready to send for more than 1 hour without a break,
  -- with no try begun on its attempt (settlement_ready_since, which note_ready_rows keeps each drain
  -- run). Listed only while it is still so now: ready, the same attempt, no try begun.
  select s.payment_id, p.job_id, s.kind, s.kind || '_not_started',
         s.kind || ' attempt ' || s.attempt::text || ' ready since ' || s.since::text
           || ' and no try begun (settlement_ready_since, note_ready_rows)',
         s.since, true,
         case s.kind when 'transfer' then p.transfer_cents else p.refund_cents end,
         p.last_error, p.id::text
    from public.settlement_ready_since s
    join public.payments p on p.id = s.payment_id
   where s.since < now() - interval '1 hour'
     and ((s.kind = 'transfer' and s.attempt = p.transfer_attempts
           and p.transfer_sent_attempt is distinct from p.transfer_attempts
           and exists (select 1 from public.transfers_ready r where r.id = p.id))
       or (s.kind = 'refund' and s.attempt = p.refund_attempts
           and p.refund_sent_attempt is distinct from p.refund_attempts
           and exists (select 1 from public.refunds_ready r where r.id = p.id)))
  union all
  -- A12-03 part 1: the same rows once a try began on their attempt, while that side has no saved error
  -- (the exact complement of the transfer arm's and the refund arm's ready rows, money_timers: those
  -- list a ready row only with its side's own error, never 'reopened'). Since: the row's first note,
  -- which the begin does not move; after the same 1 hour. A closed attempt is not ready (the queues
  -- leave it out), so the 23-hour stop lists it there instead.
  select s.payment_id, p.job_id, s.kind, s.kind || '_no_answer_yet',
         s.kind || ' attempt ' || s.attempt::text || ' ready since ' || s.since::text || ', its try begun at '
           || coalesce((case s.kind when 'transfer' then p.transfer_sent_at else p.refund_sent_at end)::text, 'an unknown time')
           || ', and no answer recorded (settlement_ready_since, note_ready_rows)',
         s.since, true,
         case s.kind when 'transfer' then p.transfer_cents else p.refund_cents end,
         p.last_error, p.id::text
    from public.settlement_ready_since s
    join public.payments p on p.id = s.payment_id
   where s.since < now() - interval '1 hour'
     and ((s.kind = 'transfer' and s.attempt = p.transfer_attempts
           and p.transfer_sent_attempt = p.transfer_attempts
           and not coalesce(p.last_error like 'transfer: %' and p.last_error not like 'transfer: reopened %', false)
           and exists (select 1 from public.transfers_ready r where r.id = p.id))
       or (s.kind = 'refund' and s.attempt = p.refund_attempts
           and p.refund_sent_attempt = p.refund_attempts
           and not coalesce(p.last_error like 'refund: %' and p.last_error not like 'refund: reopened %', false)
           and exists (select 1 from public.refunds_ready r where r.id = p.id)))
  union all
  -- A12-01: a refund asked that had not fully gone through when a card dispute for part of the charge
  -- was lost: apply_payment_event marks the payment refunded (20261115000600, its :258-259), so no
  -- other refund line and no queue holds it. A13-01: the lost disputes are counted by themselves
  -- (v.lost; each amount as chargeback_cents counts it, E:333-337: coalesce(amount_cents, the
  -- charge)); the others chargeback_cents counts (open, or closed with no known result: not a
  -- warning, not won, not lost) are v.undecided. Listed while what Stripe recorded as refunded plus
  -- the lost amount is less than the refund asked; an undecided dispute never ends the line and never
  -- lowers its amount, it only makes the code refund_after_dispute_pending (the bank first). A hand
  -- refund of the rest (charge.refunded) ends it, and a dispute lost for the whole charge never shows
  -- it. A recorded refund failure has its own lines (refund_failed_dispute_lost while it is not
  -- arranged), so none here. cents: the refund asked less those two. Since: the first lost dispute's
  -- close, for both codes.
  select p.id, p.job_id, 'refund'::text,
         case when v.undecided > 0 then 'refund_after_dispute_pending' else 'refund_after_dispute_lost' end,
         'refund asked ' || p.refund_cents::text || ', refunded in Stripe ' || coalesce(p.refunded_cents, 0)::text
           || ', card disputes lost ' || v.lost::text
           || case when v.undecided > 0
                   then ', other card disputes with no known result ' || v.undecided::text
                        || ': the payment is refunded and the app sends nothing more; wait for the bank before any refund by hand'
                   else ': the payment is refunded and the app sends nothing more; refund the rest by hand in Stripe after checking what the customer got back' end,
         (select min(d.closed_at) from public.payment_disputes d where d.payment_id = p.id and d.status = 'lost'),
         true,
         p.refund_cents - coalesce(p.refunded_cents, 0) - v.lost,
         p.last_error, p.id::text
    from public.payments p
    cross join lateral (
      -- S4b (Gemini review of S4, claim 3): an inquiry still open has no known result either.
      select coalesce(sum(coalesce(d.amount_cents, p.charge_amount_cents)) filter (where d.status = 'lost'), 0)::integer as lost,
             coalesce(sum(coalesce(d.amount_cents, p.charge_amount_cents))
                        filter (where d.status not in ('won', 'lost')
                                  and (d.closed_at is null or d.status not like 'warning\_%')), 0)::integer as undecided
        from public.payment_disputes d where d.payment_id = p.id) v
   where p.provider = 'stripe' and p.status = 'refunded'
     and coalesce(p.refund_cents, 0) > 0
     and coalesce(p.refunded_cents, 0) + v.lost < p.refund_cents
     and exists (select 1 from public.payment_disputes d where d.payment_id = p.id and d.status = 'lost')
     and not exists (select 1 from public.payment_refund_failures f where f.payment_id = p.id)
  union all
  -- A9-02: a time the event scan could not read, until a developer clears it (clear_event_scan_gap).
  select null::uuid, null::uuid, 'system'::text, 'event_scan_gap'::text,
         'Stripe events from ' || g.missing_from::text || ' to ' || g.missing_to::text
           || ' were not all read by the event scan: compare Stripe''s events of that time with payment_events, apply what is missing, then clear_event_scan_gap('
           || g.id::text || ', ''<what you found>'')',
         g.missing_from, true, null::integer, null::text, 'event_gap:' || g.id::text
    from public.event_scan_gaps g
   where g.cleared_at is null
$fn$;
revoke all on function public.payment_attention_more() from public, anon, authenticated;
grant execute on function public.payment_attention_more() to service_role;
comment on function public.payment_attention_more() is
  'M2: the payment_attention arms added after attention_plain, in its arm columns (payment_id, job_id, what, code, old, since, overdue, cents, more, ref). M2-1: a task with an expected row that never reported, late after expected_from + stale_after. M2-2: cancel_unconfirmed for a row of intents_to_cancel whose cancel is unproven 1 day after its first unproven answer (payment_intent_checks). A5 point 12 (money_not_moving), A9 PART 2 b: a held job payment that the automatic approval must pay (auto_approval_deadline is not null) on a job completed more than 169 hours ago, since completed_at + 169 hours. A9 PART 2 b (2): payout_not_automatic, a held stripe job payment completed more than 169 hours ago with nothing asked, no card dispute, no reversal park and no open issue report that the approval refuses (auto_approval_deadline is null: today only a recorded refund failure), since completed_at. A5-04 (iv): transfer_not_started and refund_not_started, a row ready for more than 1 hour without a break and no try begun on its attempt (settlement_ready_since), while it is still so. A12-01, A13-01: refund_after_dispute_lost, a stripe payment marked refunded after a lost card dispute while what Stripe recorded as refunded plus the lost disputes'' amount is less than the refund asked, with no recorded refund failure; refund_after_dispute_pending instead while another dispute counted in chargeback_cents is not lost (open, or no known result); since the first lost dispute''s close. A12-03 part 1: transfer_no_answer_yet and refund_no_answer_yet, the same ready rows once a try began on their attempt while that side has no saved error (the complement of the ready rows the transfer and refund arms list), since the row''s first note. service_role only; read by payment_attention. S6 (20261128050000): customer_suspended_held, a completed job whose customer is suspended with its payment held and directed nowhere (customer_suspended_hold) and no open issue report, since completed_at; payout_not_automatic leaves those rows out. S4b (Gemini review of S4): an inquiry still open counts as a dispute with no known result (refund_after_dispute_pending).';

-- ---------------------------------------------------------------------------
-- A4. The code's sentence.
-- ---------------------------------------------------------------------------
create or replace function public.payment_attention_codes()
returns table (code text, reason text, finish text)
language sql immutable
set search_path = public, pg_temp
as $fn$
  values
    ('transfer_reversed',          'The worker''s payout was taken back in Stripe. To settle this money, ask your developer.', 'developer'),
    -- M1b (A4-07): under an open card dispute the worker's side is refused (resolve_job_dispute,
    -- resolve_tip) and no refund is sent (refunds_due needs no card dispute), so the bank decides first.
    ('transfer_reversed_disputed', 'The worker''s payout was taken back in Stripe, and the customer also disputed the card charge with their bank. Paying the worker again is refused while the dispute is open, and no refund is sent either. Answer the dispute in Stripe and wait for the bank to decide.', 'bank'),
    ('transfer_stopped',          'Sending the worker''s payout stopped after Stripe said no.', 'developer'),
    ('transfer_no_answer',         'Stripe has not confirmed the worker''s payout for a day.', 'developer'),
    ('transfer_card_dispute',      'The customer disputed the card charge. The payout waits for the bank.', 'bank'),
    ('transfer_issue_open',        'An issue report is open. The payout waits for your decision.', 'app'),
    ('transfer_already_recorded',  'A payout is already recorded for this payment. Ask your developer.', 'developer'),
    -- M1b (A4-07): the predicate proves only that the app will not send it; any refund failure ever
    -- recorded reserves the whole charge, so "what is left" is not known.
    ('transfer_more_than_left',    'The app will not send this payout by itself, because refunds on this payment, or a refund that failed, may leave less than the payout. The app cannot tell the exact amount left. Ask your developer.', 'developer'),
    ('transfer_payee_gone',        'The worker''s account was suspended or deleted, so this payout cannot be sent. Ask your developer.', 'developer'),
    -- M1b (A4 tip history): resolve_tip(id, 'refund') works for a held tip that was never sent.
    -- O1-G: resolve_tip is service_role only, so the refund is the developer's step.
    ('tip_payee_gone',             'The worker''s account was suspended or deleted, so this tip cannot be sent. To refund the tip to the customer, ask your developer.', 'developer'),
    ('transfer_payout_review',     'Stripe has not cleared the worker''s payout account yet, so the payout waits. Stripe can also refuse an account; your developer can check which.', 'developer'),
    ('transfer_no_payout_account', 'The worker has not finished setting up payouts. The money waits for them.', 'worker'),
    -- M2-3 (R-E): a refusal that repeats for 3 days now stops the payout (then transfer_stopped).
    ('transfer_balance_low',       'Stripe last refused this worker''s payout because your Stripe balance was too low. The app keeps trying, and stops if Stripe still says no after 3 days. Add money to your Stripe balance.', 'stripe'),
    -- M1b (A4-07): a timeout is not a refusal; the line covers both and reads only a transfer error.
    -- M1c (A5-06): a timeout can follow a send Stripe accepted, so the line never says it did not go through.
    ('transfer_retrying',          'The app has no answer from Stripe that the worker''s payout went through. Stripe refused the last try, or the app got no answer it could read, so the money may or may not have moved. The app keeps trying by itself. Ask your developer if this stays.', 'developer'),
    -- A5-04 (iv): ready for 1 hour and never started; the drain may be stuck on other rows or not running.
    ('transfer_not_started',       'The worker''s payout was first seen ready to send more than an hour ago, and its next try has not started. Ask your developer.', 'developer'),
    -- A12-03 part 1: a try began and no answer was recorded (the send is in flight, or its
    -- write-back was lost); the same key is sent again each run until the 23-hour stop.
    ('transfer_no_answer_yet',     'The worker''s payout was first seen ready to send more than an hour ago. A try has started, and the app has not recorded an answer for it yet. The app keeps trying by itself. Ask your developer if this stays.', 'developer'),
    ('transfer_partly_reversed',   'Part of the worker''s payout was taken back. Ask your developer.', 'developer'),
    ('refund_stopped',             'Sending the customer''s refund stopped after Stripe said no.', 'developer'),
    ('refund_no_answer',           'Stripe has not confirmed the customer''s refund for a day.', 'developer'),
    ('refund_card_dispute',        'The customer disputed the card charge. The refund waits for the bank.', 'bank'),
    ('refund_partly_landed',       'Part of this charge was already refunded in Stripe. Finish the refund in Stripe.', 'stripe'),
    ('refund_more_than_left',      'The refund is bigger than what is left after the payout. Ask your developer.', 'developer'),
    -- M1c (A5-06, A4-05): the amount shown is the refund asked, not what is still owed after a
    -- failed refund that was arranged another way.
    ('refund_failed_before',       'A refund on this charge failed before, so the app does not send this refund by itself. The amount shown is the refund asked, not always what the customer is still owed. Check in Stripe, and in how the failed refund was arranged, what is still owed, and refund only that by hand in Stripe.', 'stripe'),
    ('refund_no_intent',           'There is no Stripe payment to refund. Ask your developer.', 'developer'),
    ('refund_retrying',            'The app has no answer from Stripe that the customer''s refund went through. Stripe refused the last try, or the app got no answer it could read, so the money may or may not have moved. The app keeps trying by itself. Ask your developer if this stays.', 'developer'),
    ('refund_not_started',         'The customer''s refund was first seen ready to send more than an hour ago, and its next try has not started. Ask your developer.', 'developer'),
    ('refund_no_answer_yet',       'The customer''s refund was first seen ready to send more than an hour ago. A try has started, and the app has not recorded an answer for it yet. The app keeps trying by itself. Ask your developer if this stays.', 'developer'),
    ('refund_unconfirmed',         'A refund was sent. Stripe has not confirmed it yet. If this stays for a day, ask your developer.', 'developer'),
    -- M1b (A4-03): a failed amount is never shown as a debt. Marking it done is
    -- resolve_refund_failure(payment, note): it records how it was settled and moves no money, so it
    -- also records a refund that was already settled another way. O1-G: resolve_refund_failure is
    -- service_role only, so marking it done is the developer's step (for refund_failed_several too).
    ('refund_failed',              'Stripe could not return money to the customer''s card. The amount shown is what that refund tried to return, not always what the customer is still owed. Before you pay anything, check in Stripe for a later refund of this payment that went through, a card dispute, or a payment you already made to the customer. Pay only what is still owed, another way. Then ask your developer to mark it done, also when nothing more was owed.', 'developer'),
    -- A2-04: two or more failures on one payment. A later refund can be a new try for the same
    -- money (the app's refund failed, then one by hand), so the sum is not always what is owed.
    -- M1b (A4-03): the amount shown is the sum capped at the charge, and the sentence says so.
    ('refund_failed_several',      'Stripe could not return money to the customer''s card, more than once. The amount shown adds up the failed refunds, but never more than the charge, and a later failure can be a new try for the same money, so it is not what the customer is still owed. Before you pay anything, check in Stripe for a refund of this payment that went through, a card dispute, or a payment you already made to the customer. Pay only what is still owed, another way. Then ask your developer to mark it done, also when nothing more was owed.', 'developer'),
    -- M1b: the bank may return the money to the customer, so nothing is paid before it decides.
    -- M1c (A5-06): only while a card dispute is open.
    ('refund_failed_disputed',    'Stripe could not return money to the customer''s card, and the customer also disputed the charge with their bank. Do not pay the customer another way while the dispute is open: the bank may return the money to them. Answer the dispute in Stripe first.', 'bank'),
    -- M1c (A5-06): the card dispute is closed and lost: the bank already returned the disputed amount.
    ('refund_failed_dispute_lost', 'Stripe could not return money to the customer''s card, and the customer won a card dispute with their bank, so the bank already gave the customer the disputed amount from your Stripe balance. The failed refund is not a debt for the money the bank returned, so do not pay that again. Ask your developer what, if anything, is still owed.', 'developer'),
    -- M1c (A5-06): the card dispute is closed, neither won nor lost: the app cannot tell the outcome.
    ('refund_failed_dispute_unclear', 'Stripe could not return money to the customer''s card, and the customer''s card dispute with their bank is closed, but the app cannot tell who kept the money. Do not pay the customer another way before your developer checks it. Ask your developer.', 'developer'),
    -- A12-01: the amount shown is the refund asked less what Stripe recorded as refunded and the
    -- disputed amount; the owner checks in Stripe first.
    ('refund_after_dispute_lost',  'The customer won a card dispute with their bank for part of this charge, and the refund the app asked for had not fully gone through. The app no longer sends that refund. Check in Stripe what the customer got back, and refund only the rest by hand there.', 'stripe'),
    -- A13-01: the same, while another dispute of the charge has no known result: nothing by hand yet.
    ('refund_after_dispute_pending', 'The customer won a card dispute with their bank for part of this charge, and the refund the app asked for had not fully gone through. The app no longer sends that refund. The bank has not decided another dispute for this charge, or the app cannot tell its result. Do not refund by hand yet. Answer the open dispute in Stripe and wait for the bank. If Stripe shows no open dispute, ask your developer.', 'bank'),
    ('amount_differs',             'Stripe charged a different amount than the app expected. Ask your developer.', 'developer'),
    ('status_unusual',             'This payment is in an unusual state. Ask your developer.', 'developer'),
    -- M1b (A4-05): after a failed refund the refunded total never goes down, so this can be a
    -- counting error and not a loss (finding 2, M3).
    ('money_short',                'The app counts more money out of Stripe than this job brought in. It can be a real loss, for example a card dispute lost after the worker was paid, or a counting error after a refund failed. Ask your developer before you try to get money back.', 'developer'),
    ('card_dispute_open',          'The customer disputed the card charge with their bank. Answer it in Stripe.', 'bank'),
    ('card_dispute_unclear',       'The bank closed the customer''s card dispute, but the app cannot tell who kept the money. Ask your developer.', 'developer'),
    -- M1b (A4-07): a lost dispute is a known outcome; the payout asked for is not sent (the payment
    -- is refunded) and no decision in the app pays the worker under a card dispute.
    ('card_dispute_lost',          'The customer won a card dispute with their bank, so the bank took the charge back from your Stripe balance. The worker''s payout is not sent by itself. Whether the worker is still paid is your decision. Ask your developer.', 'developer'),
    -- A12-04: what each way gives is cancel_job's (20261115000500_money_notices.sql:54-63, :100-132:
    -- a started job, or a dated one the worker arrived at, keeps a fee) and ban_user's
    -- (20261108000000_lean_v1.sql:196-230); refunds_due waits while a card dispute holds the money.
    ('job_stuck',                  'This job is paid but still not finished 7 days after its date, or 7 days after the hire if it has no date, so its payment stays held. The customer can cancel the job. The cancellation rules of the job then decide the refund: the full amount, or the amount less a cancellation fee that the worker keeps. The refund is asked for at once, but it can wait, for example while a bank reviews a card dispute. Suspending the worker''s account also cancels this job and asks for a full refund to the customer, but it cancels every unfinished job of that account, also the jobs it posted as a customer. Ask your developer if neither fits.', 'developer'),
    ('job_closed_money_held',      'This job was cancelled while its payment was still held. You can refund the customer here. To pay the worker, ask your developer.', 'app'),
    -- S6 (root A): customer_suspended_hold; admin_decide_line pays the worker or refunds the customer.
    ('customer_suspended_held',    'The customer''s account was suspended before they approved this finished job, so its payment is not released by itself. Decide who gets the money.', 'app'),
    -- A5 point 12: the automatic approval pays at the latest 168 hours after completion; nothing in
    -- the app pays a completed job without an issue report but the customer's approval and that clock.
    ('money_not_moving',           'This job was completed more than 7 days ago and its payment is still held. The automatic approval should have asked for the worker''s payout by then. Ask your developer.', 'developer'),
    -- A9 PART 2 b (2): the one cause today is a recorded refund failure (release_clock.sql:149).
    ('payout_not_automatic',       'This job was completed more than 7 days ago and its payment is still held. A refund on this payment failed before, so the app does not pay the worker by itself. Ask your developer.', 'developer'),
    -- M1b (A4-07): a failed part refund leaves the refunded total as it was, so the rest shown can be wrong.
    ('refund_outside_app',         'Part of this payment was refunded in Stripe, outside the app, and the app has not decided what happens to the rest. The amount shown may be wrong if a refund failed. Ask your developer.', 'developer'),
    -- M1b (A4-07): no money recorded is not proof that none was taken.
    ('cancel_unconfirmed',         'The app closed this payment because it had no record of money for it, but Stripe has not confirmed that the payment is closed. Money may still have been taken from the card. Ask your developer to check it in Stripe.', 'developer'),
    ('issue_open',                 'A customer reported an issue. Decide who gets the money.', 'app'),
    ('issue_no_show',              'A worker reported that the customer was not there. Decide who gets the money.', 'app'),
    ('event_failed',               'A message from Stripe was received, but the app could not use it. Ask your developer.', 'developer'),
    -- A9-02: from when to when is in the detail.
    ('event_scan_gap',             'Some messages from Stripe about payments in one period may not have reached the app, so a payment change from that time, such as a failed refund, may be missing from the app. The period is in the detail. Your developer compares Stripe''s events of that period with the app, then clears this line. Ask your developer.', 'developer'),
    ('timer_missing',              'An automatic task is not set up. Ask your developer.', 'developer'),
    ('timer_failed',               'An automatic task failed on its last run. Ask your developer.', 'developer'),
    ('timer_late',                 'An automatic task has not finished on time. Ask your developer.', 'developer'),
    ('vault_missing',              'A setting the automatic tasks need is missing. Ask your developer.', 'developer'),
    ('push_stuck',                 'Notifications are not going out. Ask your developer.', 'developer')
$fn$;
revoke all on function public.payment_attention_codes() from public, anon, authenticated;
grant execute on function public.payment_attention_codes() to service_role;
comment on function public.payment_attention_codes() is
  'M1: every payment_attention code with its plain sentence (reason, what the owner reads) and its finish: app (a decision the app makes), stripe (done in the Stripe dashboard), bank (the card network decides; answer the dispute in Stripe), worker (the worker must act), wait (the app ends it by itself), developer (nobody else can end it safely). service_role only. M2-3 (refusal_limit): the transfer_balance_low sentence says the app stops after 3 days of refusals. A5 point 12 (money_not_moving): one code added. A5-04 (iv): transfer_not_started and refund_not_started added. A12-01: refund_after_dispute_lost added; A13-01: refund_after_dispute_pending added. A12-03 part 1: transfer_no_answer_yet and refund_no_answer_yet added. O1 (admin_attention): the job_closed_money_held sentence says the admin can refund the customer in the app, and that paying the worker is the developer''s; transfer_reversed is the developer''s (no decision in the app; tips share the code). O1-G: tip_payee_gone, refund_failed and refund_failed_several are the developer''s (resolve_tip and resolve_refund_failure are service_role only, so no line in the app can end them), and their sentences say so. S6 (20261128050000): customer_suspended_held added, finish app (admin_decide_line).';

-- ---------------------------------------------------------------------------
-- A5. Something to resolve.
-- ---------------------------------------------------------------------------
create or replace function public.resolve_job_dispute(p_job_id uuid, p_in_favour_of text, p_note text default null) returns public.payments
language plpgsql security definer set search_path = public, pg_temp as $fn$
declare
  v_now        timestamptz := now();
  v_job        public.jobs;
  v_payment    public.payments;
  v_dispute    public.job_disputes;
  v_before     public.payments;
  v_worker_won boolean;
  v_park       boolean;
  v_undirected boolean;
  v_fee        integer;
  v_charge     integer;
begin
  if p_in_favour_of is null or p_in_favour_of not in ('worker', 'customer') then
    raise exception 'Resolve in favour of the worker or the customer';
  end if;
  v_worker_won := (p_in_favour_of = 'worker');

  select * into v_job from public.jobs where id = p_job_id for update;
  if not found then raise exception 'Job not found'; end if;
  select * into v_payment from public.payments
   where job_id = p_job_id and kind = 'job_payment' and status not in ('failed', 'voided') for update;
  select * into v_dispute from public.job_disputes
   where job_id = p_job_id and status = 'open' for update;
  if public.payment_transfer_unconfirmed(v_payment) then
    raise exception 'A transfer to the worker was sent and its result is not recorded yet: record it or reopen it first.';
  end if;
  v_before := v_payment;

  v_park := v_payment.id is not null and v_payment.transfer_reversed_at is not null;
  v_undirected := v_payment.id is not null and v_payment.status = 'held'
                  and coalesce(v_payment.refund_cents, 0) = 0 and coalesce(v_payment.transfer_cents, 0) = 0
                  and v_payment.release_requested_at is null;

  -- S6 (root A): a suspended customer's completed, held, undirected payment is something to resolve.
  if v_dispute.id is null and not v_park and not (v_job.status = 'cancelled' and v_undirected)
     and not public.customer_suspended_hold(v_job, v_payment) then
    raise exception 'This job has nothing to resolve';
  end if;

  if v_dispute.id is not null then
    update public.job_disputes
       set status = 'resolved', resolved_at = v_now, resolution_note = p_note
     where id = v_dispute.id;
  end if;

  if v_payment.id is null then
    return null;   -- a claim with no money row: closed, nothing moves
  end if;
  v_charge := v_payment.charge_amount_cents;

  if v_job.status = 'completed' then
    if v_worker_won then
      if v_payment.chargeback_at is not null then
        raise exception 'This payment is under review by the card issuer and cannot be released';
      end if;
      -- The normal release; a reversal park is cleared here and in the late-cancel fee branch below,
      -- incrementing transfer_attempts so R5's idempotency key changes.
      update public.payments
         set release_reason = 'dispute_resolved', release_requested_at = v_now,
             transfer_cents = amount_cents - platform_fee_cents, refund_cents = 0,
             transfer_attempts = transfer_attempts + (case when v_park then 1 else 0 end),
             transfer_reversed_at = null,
             updated_at = v_now
       where id = v_payment.id returning * into v_payment;
    else
      update public.payments
         set refund_cents = v_charge, transfer_cents = 0, refund_reason = 'dispute_refund',
             updated_at = v_now
       where id = v_payment.id returning * into v_payment;
    end if;

  elsif v_job.status = 'cancelled' then
    if v_dispute.id is not null and v_job.cancel_reason = 'customer_no_show' then
      if v_worker_won then
        -- S6b: as the other worker branches, never while a card dispute is open.
        if v_payment.chargeback_at is not null then
          raise exception 'This payment is under review by the card issuer and cannot be released';
        end if;
        v_fee := public.cancellation_fee_cents(p_job_id, v_payment.amount_cents);
        update public.payments
           set transfer_cents = v_fee, refund_cents = v_charge - v_fee,
               release_reason = 'cancellation_fee', refund_reason = 'customer_no_show', release_requested_at = v_now,
               updated_at = v_now
         where id = v_payment.id returning * into v_payment;
      else
        update public.payments
           set refund_cents = v_charge, transfer_cents = 0, refund_reason = 'dispute_refund',
               updated_at = v_now
         where id = v_payment.id returning * into v_payment;
      end if;
    elsif v_worker_won and v_park and v_payment.release_reason = 'cancellation_fee'
          and coalesce(v_payment.transfer_cents, 0) > 0 then
      -- G1-1: a late-cancel fee whose transfer was reversed: sent again by the completed branch's rule.
      if v_payment.chargeback_at is not null then
        raise exception 'This payment is under review by the card issuer and cannot be released';
      end if;
      update public.payments
         set release_requested_at = v_now, transfer_attempts = transfer_attempts + 1,
             transfer_reversed_at = null, updated_at = v_now
       where id = v_payment.id returning * into v_payment;
    else
      -- Cancelled, payment still held, no open claim (withdrawn or never
      -- opened): the customer's favour only.
      if v_worker_won then
        raise exception 'A cancelled job with no open claim can only be resolved in the customer''s favour';
      end if;
      update public.payments
         set refund_cents = v_charge, transfer_cents = 0, refund_reason = 'dispute_refund',
             updated_at = v_now
       where id = v_payment.id returning * into v_payment;
    end if;

  else
    raise exception 'This job has nothing to resolve';
  end if;

  -- R5-A1: the decision is undone when it changes a refund the app sent or may have sent.
  if public.payment_refund_change_refused(v_before, v_payment.refund_cents) then
    raise exception 'A refund to the customer was sent or may have been sent. A decision cannot change the refund amount until Stripe shows that amount as refunded. Look in Stripe: refund the difference by hand there, or use settlement_send_reopen if the refund does not exist. Then decide again.';
  end if;
  return v_payment;
end $fn$;
revoke all on function public.resolve_job_dispute(uuid, text, text) from public, anon, authenticated;
grant execute on function public.resolve_job_dispute(uuid, text, text) to service_role;

create or replace function public.admin_issue_options(p_job_id uuid, p_admin uuid,
                                                      out own boolean, out sides text[], out note text)
language plpgsql
stable
set search_path = public, pg_temp
as $function$
declare
  v_job        public.jobs;
  v_payment    public.payments;
  v_dispute    public.job_disputes;
  v_park       boolean;
  v_undirected boolean;
  v_charge     integer;
  v_customer   boolean := false;
  v_worker     boolean := false;
  v_card       boolean := false;
  v_refund     boolean := false;
  v_cancelled  boolean := false;
  v_gone       boolean;
  v_pay        integer;
  v_short      boolean := false;
  v_failed     boolean := false;
begin
  own := false;
  sides := '{}'::text[];
  note := null;

  select * into v_job from public.jobs where id = p_job_id;
  if not found then
    return;
  end if;
  if coalesce(p_admin in (v_job.client_id, v_job.assigned_worker_id), false) then
    own := true;
    note := 'You cannot decide an issue on your own job. Ask another admin or your developer.';
    return;
  end if;

  -- resolve_job_dispute's own reads, in its order, without its locks.
  select * into v_payment from public.payments
   where job_id = p_job_id and kind = 'job_payment' and status not in ('failed', 'voided');
  select * into v_dispute from public.job_disputes
   where job_id = p_job_id and status = 'open';
  if public.payment_transfer_unconfirmed(v_payment) then
    note := 'A payment to the worker was sent and its result is not recorded yet, so nothing can be decided now. Ask your developer.';
    return;
  end if;
  v_park := v_payment.id is not null and v_payment.transfer_reversed_at is not null;
  v_undirected := v_payment.id is not null and v_payment.status = 'held'
                  and coalesce(v_payment.refund_cents, 0) = 0 and coalesce(v_payment.transfer_cents, 0) = 0
                  and v_payment.release_requested_at is null;
  -- S6 (root A): a suspended customer's completed, held, undirected payment is something to resolve.
  if v_dispute.id is null and not v_park and not (v_job.status = 'cancelled' and v_undirected)
     and not public.customer_suspended_hold(v_job, v_payment) then
    return;   -- resolve: 'This job has nothing to resolve'
  end if;
  -- S5 (P2-09): no money is left to move (no payment row, or refunded in full): the report can only
  -- be closed; neither money button would move anything.
  if v_payment.id is null or v_payment.status = 'refunded' then
    if v_dispute.id is not null then
      sides := array['close'];
      note := 'Nothing is left to pay or refund, so the report can only be closed.';
    end if;
    return;
  end if;
  v_charge := v_payment.charge_amount_cents;
  -- G-04: the payee's account is deleted: no branch offers the worker.
  v_gone := not exists (select 1 from public.profiles pr where pr.id = v_payment.payee_id and pr.deleted_at is null);

  if v_job.status = 'completed' then
    v_customer := not public.payment_refund_change_refused(v_payment, v_charge);
    v_refund := not v_customer;
    if v_payment.chargeback_at is not null then
      v_card := true;
    elsif not v_gone then
      v_worker := not public.payment_refund_change_refused(v_payment, 0);
      v_refund := v_refund or not v_worker;
      v_pay := v_payment.amount_cents - v_payment.platform_fee_cents;
    end if;
  elsif v_job.status = 'cancelled' then
    v_customer := not public.payment_refund_change_refused(v_payment, v_charge);
    v_refund := not v_customer;
    if v_dispute.id is not null and v_job.cancel_reason = 'customer_no_show' then
      -- G-02: as the other worker branches, no worker side while a card dispute is open.
      if v_payment.chargeback_at is not null then
        v_card := true;
      elsif not v_gone then
        v_pay := public.cancellation_fee_cents(p_job_id, v_payment.amount_cents);
        v_worker := not public.payment_refund_change_refused(v_payment, v_charge - v_pay);
        v_refund := v_refund or not v_worker;
      end if;
    elsif v_park and v_payment.release_reason = 'cancellation_fee' and coalesce(v_payment.transfer_cents, 0) > 0 then
      if v_payment.chargeback_at is not null then
        v_card := true;
      elsif not v_gone then
        v_worker := not public.payment_refund_change_refused(v_payment, v_payment.refund_cents);
        v_refund := v_refund or not v_worker;
        v_pay := v_payment.transfer_cents;
      end if;
    else
      v_cancelled := true;   -- resolve: the customer's favour only
    end if;
  else
    note := 'This job is not finished or cancelled yet, so nothing can be decided now.';
    return;
  end if;

  -- S5 (P2-09): the worker side only when the payout queue would send it (transfers_due: held or
  -- partly refunded, and no more than the charge less the refunds that landed).
  if v_worker and not (v_payment.status in ('held', 'partially_refunded')
                       and v_pay <= v_charge - coalesce(v_payment.refunded_cents, 0)) then
    v_worker := false;
    v_short := true;
  end if;
  -- S6b: a recorded refund failure reserves the whole charge in transfers_due
  -- (payment_refund_reserved_cents), so the payout queue never sends the worker's payout.
  if v_worker and exists (select 1 from public.payment_refund_failures f where f.payment_id = v_payment.id) then
    v_worker := false;
    v_failed := true;
  end if;

  sides := case when v_customer then array['customer'] else '{}'::text[] end
           || case when v_worker then array['worker'] else '{}'::text[] end;
  note := case
            when v_card then 'The worker cannot be paid while the customer''s bank reviews a card dispute on this payment.'
            when v_refund then 'A refund to the customer was sent or may have been sent, so a decision cannot change it now. Ask your developer.'
            when v_failed then 'The app will not send this payout by itself, because refunds on this payment, or a refund that failed, may leave less than the payout. The app cannot tell the exact amount left. Ask your developer.'
            when v_short then 'Part of this payment was already refunded, so the worker cannot be paid in the app.'
            when v_cancelled then 'The app cannot pay the worker of a cancelled job. If the worker must be paid, ask your developer.'
            when v_gone then 'The worker''s account was deleted, so the worker cannot be paid in the app.'
          end;
end;
$function$;
revoke all on function public.admin_issue_options(uuid, uuid) from public, anon, authenticated, service_role;
comment on function public.admin_issue_options(uuid, uuid) is
  'O1: the decision open on a job for one admin. own: the admin is the job''s customer or hired worker (nothing offered). sides: the sides resolve_job_dispute accepts now, customer first, from its own branches read without a lock (a transfer whose result is not recorded, no issue and no park and no cancelled undirected payment, an unfinished job: none; a card dispute: no worker, also on a no-show claim; a refund it may not change: not that side; a cancelled job outside the no-show and fee-park branches: the customer only; a payee whose account is deleted: no worker, in every branch). S5 (P2-09): no payment row or a payment refunded in full, with an open report: only ''close''; a worker side only when the payout queue would send it (held or partly refunded, the payout within the charge less the refunds that landed). note: null, or one plain sentence why a side is not offered. Owner only. S6 (20261128050000): a completed job under customer_suspended_hold is something to resolve, through the completed branch. S6b: no worker side when a refund failure is recorded for the payment (it reserves the whole charge, so transfers_due never sends it); the note is transfer_more_than_left''s sentence.';

-- ---------------------------------------------------------------------------
-- A6. A deciding code.
-- ---------------------------------------------------------------------------
create or replace function public.admin_attention()
returns table (key text, what text, reason text, since timestamptz, overdue boolean, cents integer,
               detail text, code text, finish text, payment_id uuid, job_id uuid, decisions text[],
               job_title text, customer_first_name text, worker_first_name text,
               report_reason text, report_details text, report_at timestamptz,
               customer_phone text, customer_email text, worker_phone text, worker_email text,
               arrived_at timestamptz, work_started_at timestamptz, completed_at timestamptz,
               cancelled_at timestamptz, decision_note text)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $function$
#variable_conflict use_column
declare
  v_uid uuid := auth.uid();
begin
  perform public.require_active_caller();
  if not public.current_user_is_admin() then
    raise exception 'Only admins may see this list';
  end if;

  return query
  select l.key, l.what, l.reason, l.since, l.overdue, l.cents, l.detail, l.code, l.finish, l.payment_id, l.job_id,
         coalesce(o.sides, '{}'::text[]),
         j.title,
         case when s.show then case when cp.deleted_at is not null then 'Deleted user'
                                    else nullif(split_part(btrim(cp.full_name), ' ', 1), '') end end,
         case when s.show then case when wp.deleted_at is not null then 'Deleted user'
                                    else nullif(split_part(btrim(wp.full_name), ' ', 1), '') end end,
         case when s.show then r.reason::text end,
         case when s.show then r.details end,
         case when s.show then r.created_at end,
         case when s.show and cp.deleted_at is null then nullif(cu.phone::text, '') end,
         case when s.show and cp.deleted_at is null then nullif(cu.email::text, '') end,
         case when s.show and wp.deleted_at is null then nullif(wu.phone::text, '') end,
         case when s.show and wp.deleted_at is null then nullif(wu.email::text, '') end,
         case when s.show then j.arrived_at end,
         case when s.show then ws.started_at end,
         case when s.show then j.completed_at end,
         case when s.show then j.cancelled_at end,
         -- S5 (P2-01): a payout waiting on a report (a job's or a tip's) is decided on that report's card.
         coalesce(o.note, case when l.code = 'transfer_issue_open' then 'Decide this on the card of the issue report.' end)
    from public.admin_attention_lines() l
    left join public.jobs j on j.id = l.job_id
    left join lateral (
      select x.sides, x.note
        from public.admin_issue_options(j.id, v_uid) x
       where l.code in ('issue_open', 'issue_no_show', 'job_closed_money_held', 'customer_suspended_held')
         and j.id is not null
    ) o on true
    cross join lateral (select cardinality(coalesce(o.sides, '{}'::text[])) > 0 as show) s
    left join public.profiles cp on cp.id = j.client_id
    left join public.profiles wp on wp.id = j.assigned_worker_id
    left join auth.users cu on cu.id = j.client_id
    left join auth.users wu on wu.id = j.assigned_worker_id
    left join public.job_work_starts ws on ws.job_id = j.id
    left join lateral (
      select d.reason, d.details, d.created_at
        from public.job_disputes d
       where d.job_id = j.id and d.status = 'open'
       order by d.created_at
       limit 1
    ) r on true
   order by l.since, l.key;
end;
$function$;
revoke all on function public.admin_attention() from public, anon, authenticated, service_role;
grant execute on function public.admin_attention() to authenticated;
comment on function public.admin_attention() is
  'O1: the owner''s list for an active admin in the app (require_active_caller first, then ''Only admins may see this list''). One row per line (admin_attention_lines), ordered by since then key. decisions: the sides admin_decide_line accepts now (admin_issue_options: customer, worker, or close), on issue_open, issue_no_show and job_closed_money_held lines only (S5, P2-01: not on transfer_issue_open, whose report has its own line; its note says so), never on the admin''s own job; job_title on every line with a job; names (''Deleted user'' for a deleted account), the open issue''s reason, details and time, the sign-in phone and email from auth.users (none for a deleted account) and the job''s arrived, work started (job_work_starts), completed and cancelled times only when decisions is not empty; decision_note: null or one sentence why a side is not offered. Contacts go into no notice, seen row or log. S6 (20261128050000): customer_suspended_held is a deciding line too.';

create or replace function public.admin_decide_line(p_job_id uuid, p_key text, p_in_favour_of text)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_uid     uuid := auth.uid();
  v_job     public.jobs;
  v_payment public.payments;
  v_dispute public.job_disputes;
  v_options record;
begin
  perform public.require_active_caller();
  if not public.current_user_is_admin() then
    raise exception 'Only admins may decide issues';
  end if;
  if p_in_favour_of is null or p_in_favour_of not in ('customer', 'worker', 'close') then
    raise exception 'Resolve in favour of the worker or the customer';
  end if;
  -- resolve_job_dispute's own lock order (the job, the payment, the open issue), taken before the
  -- card and the options are read: two admins deciding one job take turns, and both come from locked rows.
  select * into v_job from public.jobs where id = p_job_id for update;
  if not found then
    raise exception 'Job not found';
  end if;
  select * into v_payment from public.payments
   where job_id = p_job_id and kind = 'job_payment' and status not in ('failed', 'voided') for update;
  select * into v_dispute from public.job_disputes
   where job_id = p_job_id and status = 'open' for update;
  -- S5 (P2-03, P2-01): the card the admin read is still the card: its key (code, payment, report or
  -- payment ref) is on the list, for this job, on a deciding code, naming the job payment it moves.
  if not exists (select 1 from public.admin_attention_lines() l
                  where l.key = p_key and l.job_id = p_job_id
                    and l.code in ('issue_open', 'issue_no_show', 'job_closed_money_held', 'customer_suspended_held')
                    and l.payment_id is not distinct from v_payment.id) then
    raise exception 'This card changed since you read it. Read it again before you decide.';
  end if;
  select * into v_options from public.admin_issue_options(p_job_id, v_uid);
  if v_options.own then
    raise exception '%', v_options.note;
  end if;
  if not (p_in_favour_of = any (v_options.sides)) then
    raise exception 'This decision is not open for this job now. Reload the list.';
  end if;

  if p_in_favour_of = 'close' then
    -- S5 (P2-09): nothing is left to move: the report is closed as resolve_job_dispute closes it, and
    -- no payment row is touched.
    update public.job_disputes
       set status = 'resolved', resolved_at = now(),
           resolution_note = 'Closed in the app by a Brazos admin. No money moved.'
     where id = v_dispute.id;
  else
    perform public.resolve_job_dispute(p_job_id, p_in_favour_of, 'Decided in the app by a Brazos admin.');
  end if;
  insert into public.admin_decisions (admin_id, job_id, payment_id, side, report_id, closed_only)
  values (v_uid, p_job_id, v_payment.id, case when p_in_favour_of = 'close' then 'customer' else p_in_favour_of end,
          v_dispute.id, p_in_favour_of = 'close');
end;
$function$;
revoke all on function public.admin_decide_line(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.admin_decide_line(uuid, text, text) to authenticated;
comment on function public.admin_decide_line(uuid, text, text) is
  'S5: an active admin decides the card he read (require_active_caller first; ''Only admins may decide issues''; ''Resolve in favour of the worker or the customer'' for a side other than customer, worker or close; the job, payment and open issue locks in resolve''s own order; ''Job not found''). Under the locks the line with p_key must still be on the list for this job, on issue_open, issue_no_show or job_closed_money_held, naming the locked job payment; otherwise ''This card changed since you read it. Read it again before you decide.'' Then the admin''s own job is refused, and a side the options do not offer now: ''This decision is not open for this job now. Reload the list.''. customer or worker: resolve_job_dispute(job, side, ''Decided in the app by a Brazos admin.''), whose errors pass through unchanged; close: only the open report is resolved, note ''Closed in the app by a Brazos admin. No money moved.'', no payment row touched. One admin_decisions row (report_id; closed_only true on a close). Returns nothing; sends no notice. S6 (20261128050000): customer_suspended_held is a deciding code too.';

-- ---------------------------------------------------------------------------
-- A7. Told means told to an active customer.
-- ---------------------------------------------------------------------------
create or replace function public.stamp_completion_told() returns trigger
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
begin
  -- A key that is not a uuid names no job; it must never make the drain's write fail.
  if new.data ->> 'jobId' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    update public.jobs j
       set completion_told_at = now()
     where j.id = (new.data ->> 'jobId')::uuid
       and j.client_id = new.recipient_id
       and j.completion_told_at is null
       -- S6 (root A): a notice skipped because the customer is not active told nobody.
       and public.is_profile_active(new.recipient_id);
  end if;
  return null;
end
$fn$;
revoke all on function public.stamp_completion_told() from public, anon, authenticated, service_role;
comment on function public.stamp_completion_told() is
  'Trigger on notification_outbox: when the customer''s job_completed notice reaches sent, skipped or failed, writes jobs.completion_told_at = now() once. No caller grant. S6 (20261128050000): not for a recipient who is not active (a suspended or deleted customer is told nothing).';


-- ===========================================================================
-- ROOT C. THE SERVER KEEPS WHAT THE SCREEN SHOWED, AND THE SCREEN SHOWS THE SERVER'S FACT.
--   C1. NEW cancel_job_within_fee(job, max fee): the customer's cancel with the fee the confirm showed.
--       cancel_job_core decides as before (customer_cancelled, the caller as actor); when the fee it
--       wrote for the worker is above p_max_fee_cents, the whole cancel is undone and refused, hint
--       cancel_fee_changed: 'The cancellation fee changed since you opened this. Check the new amount
--       and confirm again.' A null limit is no limit (a confirm that named no figure). cancel_job keeps
--       its signature and behaviour for installed builds.
--   C2. release_job_payment(job), restated from 20261116400500_active_account_rule.sql: refused while
--       payments are paused, after the repeat return (P8-06).
--   C3. NEW issue_report_refusal(jobs, payments): open_job_dispute's refusals in one place (not
--       completed; an issue Brazos already decided; released; a transfer whose result is not
--       recorded), the sentence or null. open_job_dispute, restated from
--       20261128040000_admin_decision_exact.sql, reads it after its open-report return.
--       S6b (Gemini review): also refused after a decision with no report row, a full refund, the
--       customer's own approval, and (after a withdrawn report) once the review window has ended.
--   C4. NEW job_payment_facts(job): for the job's two parties, facts beside the payment row that the
--       party mask leaves out: net_transferred_cents (what the transfers left with the worker after
--       reversals; null before any transfer), issue_reportable (the customer may report an issue now:
--       issue_report_refusal is null), card_dispute ('open' while a card dispute is not closed, else
--       'lost' when one was lost, else null). No payments column, no payment_for_party change.
--       S6b (Gemini review): review_hold, customer_suspended_hold, so the worker reads why it waits.
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- C1. The customer's cancel with the fee the confirm showed.
-- ---------------------------------------------------------------------------
create or replace function public.cancel_job_within_fee(p_job_id uuid, p_max_fee_cents integer)
returns public.jobs
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_job public.jobs;
  v_fee integer;
begin
  perform public.require_active_caller();
  if auth.uid() is null or not public.is_active_user() then raise exception 'Active authentication required'; end if;
  v_job := public.cancel_job_core(p_job_id, 'customer_cancelled', auth.uid());
  -- The fee cancel_job_core directed to the worker in this call (its late branch), else none.
  select case when p.release_reason = 'cancellation_fee' then coalesce(p.transfer_cents, 0) else 0 end
    into v_fee
    from public.payments p
   where p.job_id = p_job_id and p.kind = 'job_payment' and p.status not in ('failed', 'voided');
  if p_max_fee_cents is not null and coalesce(v_fee, 0) > p_max_fee_cents then
    raise exception using
      message = 'The cancellation fee changed since you opened this. Check the new amount and confirm again.',
      hint = 'cancel_fee_changed';
  end if;
  return v_job;
end $function$;
revoke all on function public.cancel_job_within_fee(uuid, integer) from public, anon, authenticated, service_role;
grant execute on function public.cancel_job_within_fee(uuid, integer) to authenticated;
comment on function public.cancel_job_within_fee(uuid, integer) is
  'S6 (root C, P6b-02, P8-03): the customer''s cancel (cancel_job_core customer_cancelled, the signed-in caller as actor; require_active_caller first) with the fee the confirm showed. When the fee written for the worker (release_reason cancellation_fee, transfer_cents) is above p_max_fee_cents, everything is undone and refused, hint cancel_fee_changed: ''The cancellation fee changed since you opened this. Check the new amount and confirm again.'' A null limit is no limit. cancel_job(uuid,text) is unchanged for installed builds.';

-- ---------------------------------------------------------------------------
-- C2. No approval while payments are paused.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.release_job_payment(p_job_id uuid)
 RETURNS public.payments
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor uuid := auth.uid();
  v_job public.jobs;
  v_payment public.payments;
begin
  perform public.require_active_caller();
  if v_actor is null or not public.is_active_user() then raise exception 'Active authentication required'; end if;
  select * into v_job from public.jobs where id = p_job_id for update;
  if not found or v_job.client_id <> v_actor then raise exception 'Job not found'; end if;
  select * into v_payment from public.payments
   where job_id = p_job_id and kind = 'job_payment' and status not in ('failed', 'voided') for update;
  if not found then raise exception 'This job has no payment to release'; end if;
  -- Idempotent return, not a refusal: a release already requested (or already
  -- landed) returns the row with release_requested_at UNCHANGED. This is also
  -- what keeps a reversal-parked row exactly where it is.
  if v_payment.status in ('released', 'paid_out') or v_payment.release_requested_at is not null then return public.payment_for_party(v_payment); end if;
  -- S6 (root C, P8-06): the owner's payments pause, as begin_job_payment reads it (D12): the screen
  -- offers no approval while payments are paused, and the server keeps that.
  if not coalesce((select c.value = 'true'::jsonb from public.app_config c where c.key = 'paymentsEnabled'), true) then
    raise exception 'Payments are paused right now. Please try again shortly.';
  end if;
  if v_job.status <> 'completed' then raise exception 'Funds release only after the job is completed'; end if;
  if exists (select 1 from public.job_disputes d where d.job_id = p_job_id and d.status = 'open') then
    raise exception 'An open issue report is holding this payment';
  end if;
  if v_payment.chargeback_at is not null then
    raise exception 'This payment is under review by the card issuer and cannot be released';
  end if;
  -- D6: a row already directed to a refund, or parked after a reversal, is skipped.
  if coalesce(v_payment.refund_cents, 0) > 0 or v_payment.transfer_reversed_at is not null then
    raise exception 'This payment is being refunded and cannot be released';
  end if;
  if v_payment.status <> 'held' then raise exception 'This payment is not held (%)', v_payment.status; end if;

  update public.payments
     set release_requested_at = now(),
         release_reason = 'approved',
         transfer_cents = amount_cents - platform_fee_cents,
         updated_at = now()
   where id = v_payment.id returning * into v_payment;
  return public.payment_for_party(v_payment);
end $function$;

revoke all on function public.release_job_payment(uuid) from public, anon, authenticated, service_role;
grant execute on function public.release_job_payment(uuid) to authenticated;

comment on function public.release_job_payment(uuid) is
  'The customer approves the finished work. Guards: completed, no open issue report, no card dispute, not being refunded, held. Sets release_requested_at + transfer_cents (R5 transfers exactly that). A repeated call returns the row unchanged. S6 (20261128050000): refused while payments are paused (app_config paymentsEnabled, as begin_job_payment reads it): ''Payments are paused right now. Please try again shortly.'' A repeated call still returns the row.';

-- ---------------------------------------------------------------------------
-- C3. open_job_dispute's refusals in one place.
-- ---------------------------------------------------------------------------
create or replace function public.issue_report_refusal(p_job public.jobs, p_payment public.payments)
returns text
language sql
stable
set search_path = public, pg_temp
as $fn$
  select case
           when p_job.status is distinct from 'completed'
             then 'An issue can be reported once the work is submitted as complete'
           -- S5 (P2-08): Terms section 4: Brazos's decision settles the held payment.
           when exists (select 1 from public.job_disputes where job_id = p_job.id and status = 'resolved')
             then 'Brazos already decided an issue on this job, so it cannot be reported again.'
           -- The freeze only means something while the money is still holdable.
           when p_payment.status in ('released', 'paid_out')
             then 'This payment was already released and can no longer be held'
           when p_payment.id is not null and public.payment_transfer_unconfirmed(p_payment)
             then 'This payment is already on its way to the worker and can no longer be held'
           -- S6b: a decision with no report row (a suspended customer's held payment, a reversal park)
           -- settles the payment as a decided report does. Only resolve_job_dispute writes these reasons.
           when p_payment.release_reason = 'dispute_resolved' or p_payment.refund_reason = 'dispute_refund'
             then 'Brazos already decided an issue on this job, so it cannot be reported again.'
           -- S6b: refunded in full holds nothing (a part refund leaves the rest reportable).
           when p_payment.status = 'refunded'
             then 'This payment was already refunded, so an issue can no longer be reported.'
           -- S6b: the customer's own approval settles it (an automatic approval does not).
           when p_payment.release_reason = 'approved'
             then 'You approved this work, so an issue can no longer be reported.'
           -- S6b: after a withdrawn report, a new one only while the review window is open: no release
           -- asked and the automatic approval deadline not passed. A withdrawal after it is final.
           when exists (select 1 from public.job_disputes where job_id = p_job.id and status = 'withdrawn')
                and (p_payment.release_requested_at is not null
                     or coalesce(public.auto_approval_deadline(p_job.id) <= now(), false))
             then 'The time to report an issue on this job has ended.'
         end
$fn$;
revoke all on function public.issue_report_refusal(public.jobs, public.payments) from public, anon, authenticated, service_role;
comment on function public.issue_report_refusal(public.jobs, public.payments) is
  'S6 (root C): why a new issue report on this job and its job payment would be refused, or null: not completed; an issue Brazos already decided (S5, P2-08); the payment released or paid out; a transfer begun whose result is not recorded. S6b: a decision with no report row (release_reason dispute_resolved, refund_reason dispute_refund: the decided sentence); refunded in full (''This payment was already refunded, so an issue can no longer be reported.''; a part refund is no refusal); the customer''s own approval (release_reason approved: ''You approved this work, so an issue can no longer be reported.''; an automatic approval is no refusal); after a withdrawn report, a release asked or the automatic approval deadline passed (''The time to report an issue on this job has ended.''). An open report is not a refusal (open_job_dispute returns it). Read by open_job_dispute and job_payment_facts. Owner only.';

CREATE OR REPLACE FUNCTION public.open_job_dispute(p_job_id uuid, p_reason text, p_details text DEFAULT NULL::text)
 RETURNS public.job_disputes
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor uuid := auth.uid();
  v_job public.jobs;
  v_payment public.payments;
  v_dispute public.job_disputes;
  v_refusal text;
begin
  perform public.require_active_caller();
  if v_actor is null or not public.is_active_user() then
    raise exception 'Active authentication required';
  end if;
  if p_reason is null or p_reason not in
     ('not_as_described', 'incomplete', 'damage', 'no_show', 'other') then
    raise exception 'Unknown issue reason';
  end if;
  if p_details is not null and length(p_details) > 2000 then
    raise exception 'Issue details are limited to 2000 characters';
  end if;

  select * into v_job from public.jobs where id = p_job_id for update;
  if not found or v_job.client_id <> v_actor then
    raise exception 'Job not found';
  end if;
  if v_job.status <> 'completed' then
    raise exception 'An issue can be reported once the work is submitted as complete';
  end if;

  -- Idempotent-ish: an already-open report is returned rather than doubled.
  select * into v_dispute
  from public.job_disputes
  where job_id = p_job_id and status = 'open';
  if found then
    return v_dispute;
  end if;

  select * into v_payment
  from public.payments
  where job_id = p_job_id and kind = 'job_payment'
    and status not in ('failed', 'voided')
  for update;
  -- S6 (root C): the refusals live in issue_report_refusal (a decided issue, released, a transfer
  -- whose result is not recorded), which job_payment_facts reads too.
  v_refusal := public.issue_report_refusal(v_job, v_payment);
  if v_refusal is not null then
    raise exception '%', v_refusal;
  end if;

  insert into public.job_disputes (job_id, payment_id, opened_by, reason, details)
  values (p_job_id, v_payment.id, v_actor, p_reason::public.dispute_reason, p_details)
  returning * into v_dispute;

  return v_dispute;
exception
  when unique_violation then
    select * into v_dispute
    from public.job_disputes
    where job_id = p_job_id and status = 'open';
    return v_dispute;
end;
$function$;

revoke all on function public.open_job_dispute(uuid,text,text) from public, anon, authenticated, service_role;
grant execute on function public.open_job_dispute(uuid,text,text) to authenticated;

comment on function public.open_job_dispute(uuid,text,text) is
  'The customer reports an issue on a completed job, freezing release (manual and auto) while it stays open. One open report per job; a second call returns the existing one. Refused once the payment has released, and (S5, P2-08: Terms section 4, the decision settles the held payment) once Brazos decided an issue on the job: ''Brazos already decided an issue on this job, so it cannot be reported again.'' A withdrawn report is no decision. S6 (20261128050000): the refusals after the open-report return are issue_report_refusal(jobs, payments), shared with job_payment_facts.';

-- ---------------------------------------------------------------------------
-- C4. The facts beside the payment row.
-- ---------------------------------------------------------------------------
create or replace function public.job_payment_facts(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $function$
declare
  v_actor uuid := auth.uid();
  v_job public.jobs;
  v_payment public.payments;
begin
  perform public.require_active_caller();
  if v_actor is null or not public.is_active_user() then
    raise exception 'Active authentication required';
  end if;
  select * into v_job from public.jobs where id = p_job_id;
  if not found or (v_job.client_id <> v_actor and v_job.assigned_worker_id is distinct from v_actor) then
    raise exception 'Job not found';
  end if;
  select * into v_payment from public.payments
   where job_id = p_job_id and kind = 'job_payment' and status not in ('failed', 'voided');
  if not found then
    return null;
  end if;
  return jsonb_build_object(
    'payment_id', v_payment.id,
    'net_transferred_cents', (select sum(t.amount_cents - t.reversed_cents)::integer
                                from public.payment_transfers t where t.payment_id = v_payment.id),
    'issue_reportable', v_actor = v_job.client_id and public.issue_report_refusal(v_job, v_payment) is null,
    'card_dispute', case
                      when exists (select 1 from public.payment_disputes d
                                    where d.payment_id = v_payment.id and d.closed_at is null) then 'open'
                      when exists (select 1 from public.payment_disputes d
                                    where d.payment_id = v_payment.id and d.status = 'lost') then 'lost'
                    end,
    -- S6b: the finished job's payment waits for a Brazos review (says neither why nor who).
    'review_hold', public.customer_suspended_hold(v_job, v_payment)
  );
end $function$;
revoke all on function public.job_payment_facts(uuid) from public, anon, authenticated, service_role;
grant execute on function public.job_payment_facts(uuid) to authenticated;
comment on function public.job_payment_facts(uuid) is
  'S6 (root C, N1-N3): for the job''s customer or hired worker (require_active_caller first; ''Job not found'' for anyone else), the facts beside its active job payment that payment_for_party leaves out, or null when it has none: payment_id; net_transferred_cents (the transfers less what was reversed, from payment_transfers; null before any transfer); issue_reportable (the caller is the customer and issue_report_refusal is null: a report would be accepted now); card_dispute (''open'' while a card dispute is not closed, else ''lost'' when one was lost, else null); S6b: review_hold (customer_suspended_hold: the payment waits for a Brazos decision; it says neither why nor who). Read-only; no payments column is added.';


-- ===========================================================================
-- ROOT B. THE FACT IS REAL.
--   B1. transition_job_status(job, status, photos, videos), restated from
--       20261116400500_active_account_rule.sql: a completion photo that is empty or only white space is
--       refused, 'A completion photo cannot be empty' (P6b-01). The rest verbatim; its comment is new.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.transition_job_status(p_job_id uuid, p_status text, p_completion_photos jsonb DEFAULT NULL::jsonb, p_completion_videos jsonb DEFAULT NULL::jsonb)
 RETURNS public.jobs
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_user uuid := auth.uid();
  v_job public.jobs;
  v_photos jsonb := coalesce(p_completion_photos, '[]'::jsonb);
  v_videos jsonb := coalesce(p_completion_videos, '[]'::jsonb);
begin
  perform public.require_active_caller();
  select * into v_job
  from public.jobs
  where id = p_job_id
  for update;

  -- phase73: NULL-safe comparison. On an unassigned job the column is NULL, and
  -- the previous inequality test yielded NULL rather than TRUE, so the guard
  -- never fired and the caller received the row.
  if not found or v_user is null or v_job.assigned_worker_id is distinct from v_user then
    raise exception 'Job not found or not assigned to caller';
  end if;
  if not public.is_profile_active(v_user) then
    raise exception 'Active authentication required';
  end if;

  -- phase58: a retry of a transition that already landed returns the row
  -- (the sibling-RPC idempotency pattern). The retry's media is ignored -
  -- the first call's payload already landed.
  if v_job.status::text = p_status then
    return v_job;
  end if;

  if not (
    (v_job.status = 'assigned' and p_status = 'in_progress')
    or (v_job.status = 'in_progress' and p_status = 'completed')
  ) then
    raise exception 'Invalid job status transition';
  end if;
  -- R4 (D8) and A6: the held gate and the clear money, now in one place (trip_day: the trip steps
  -- read the same rule).
  if v_job.status = 'assigned' and p_status = 'in_progress' then
    perform public.require_work_money(p_job_id);
  end if;
  -- >>> trip_day: after the held gate, the start waits for the job's own day (undated: no wait).
  if v_job.status = 'assigned' and p_status = 'in_progress'
     and not public.job_day_reached(v_job.scheduled_date, now()) then
    raise exception 'This job is booked for %; the trip and the start open on that day.',
      to_char(v_job.scheduled_date, 'FMDay, FMMonth FMDD');
  end if;
  -- <<< trip_day
  if jsonb_typeof(v_photos) <> 'array' or jsonb_array_length(v_photos) > 5 then
    raise exception 'Completion photos must be an array with at most 5 entries';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(v_photos) as photo(value)
    where jsonb_typeof(photo.value) <> 'string'
      or length(photo.value #>> '{}') > 2048
  ) then
    raise exception 'Each completion photo must be a valid URL or storage reference';
  end if;
  -- R6c (D-14): the completion-photo guard. A null or empty p_completion_photos
  -- cannot mark a job complete. The shape checks above have already made
  -- v_photos an array, so its length is the whole test.
  if p_status = 'completed' and jsonb_array_length(v_photos) = 0 then
    raise exception 'At least one photo of the finished work is required to mark this job complete';
  end if;
  -- S6 (root B, P6b-01): a photo entry that is empty or only white space (S6b: tabs, new lines and
  -- no-break spaces too, not only the spaces btrim takes) names no photo.
  if p_status = 'completed' and exists (
    select 1 from jsonb_array_elements_text(v_photos) as photo(value) where photo.value ~ '^[[:space:]]*$'
  ) then
    raise exception 'A completion photo cannot be empty';
  end if;
  if jsonb_typeof(v_videos) <> 'array' or jsonb_array_length(v_videos) > 1 then
    raise exception 'Completion videos must be an array with at most 1 entry';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(v_videos) as video(value)
    where jsonb_typeof(video.value) <> 'string'
      or length(video.value #>> '{}') > 2048
  ) then
    raise exception 'Each completion video must be a valid URL or storage reference';
  end if;

  update public.jobs
  set
    status = p_status::public.job_status,
    completion_photos = case
      when p_status = 'completed' and p_completion_photos is not null then v_photos
      else completion_photos
    end,
    completion_photo_url = case
      when p_status = 'completed' and jsonb_array_length(v_photos) > 0
        then v_photos->>0
      else completion_photo_url
    end,
    completion_videos = case
      when p_status = 'completed' and p_completion_videos is not null then v_videos
      else completion_videos
    end,
    completed_at = case
      when p_status = 'completed' then coalesce(completed_at, now())
      else completed_at
    end
  where id = p_job_id
  returning * into v_job;

  -- R6c (D-14): the record of the guard — one row per completed job, written
  -- here and nowhere else. The retry branch above returns before this point,
  -- so the unique job_id can never collide on a repeated call.
  if p_status = 'completed' then
    insert into public.job_completions (job_id, completed_by, photos)
    select p_job_id, v_user, array_agg(photo.value #>> '{}' order by photo.ord)
      from jsonb_array_elements(v_photos) with ordinality as photo(value, ord);
  end if;

  return v_job;
end;
$function$;

revoke all on function public.transition_job_status(uuid,text,jsonb,jsonb) from public, anon, authenticated, service_role;
grant execute on function public.transition_job_status(uuid,text,jsonb,jsonb) to authenticated;

comment on function public.transition_job_status(uuid,text,jsonb,jsonb) is
  'THE status mover for the hired worker: assigned -> in_progress (a held, clear payment, on the job''s day) and in_progress -> completed (at least one completion photo, at most 5, and at most 1 video; a repeat returns the row). S6 (20261128050000): a completion photo that is empty or only white space is refused: ''A completion photo cannot be empty''.';

commit;
