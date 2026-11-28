-- account_state_lock — night run 2026-11-28, S3. Proof: supabase/tests/513_account_state_lock.sql
-- (one session) and a two-session run on the local stack (the night report).
--
-- WHAT WAS WRONG. An account's state (active, suspended, deleted) was read by the guard before any
-- lock, and only the hire and the counter (accept_offer, counter_offer) read it again under the
-- account lock (lock_account, ban_switch 2c) that a ban and a deletion take exclusive. So a call that
-- read "active" just before a ban or a deletion committed could still write after it: a job posted,
-- an offer sent, a payment approved, a decision made, a profile or a push token written back. And a
-- suspended account that was then deleted still read as suspended.
--
-- THE RULE. An account's state changes only under its account lock, exclusive: ban_user() on the
-- target, delete_my_account() on itself. Every guarded function takes the caller's account lock,
-- shared, inside the guard (its first statement), and reads the state only after it holds it.
--
-- THE LOCK ORDER (every function; 513 section 3 enforces the first two lines on the catalog):
--   1. the caller's account lock, shared: the guard, the first statement;
--   2. other accounts' locks, shared, before any row lock (accept_offer and counter_offer: both
--      parties, the lower id first; set_payment_customer: the account it writes for);
--      exclusive only in ban_user() (the target, after its caller's step 1), delete_my_account()
--      (itself, first; exempt from the guard) and repair_suspended_jobs() (migration time only); none
--      of them asks for another account lock after its exclusive one;
--   3. job rows (by id when there are several);
--   4. payment rows;
--   5. job_offers, job_disputes and the other rows.
--   No new deadlock: an account lock waits only on an exclusive holder; an exclusive holder then waits
--   only on rows; a caller waiting on an account lock holds no row yet (steps 1 and 2 come first). The
--   four trigger functions that reach a guarded function (notify_on_bid, snapshot_job_agreement,
--   enforce_tip_ceiling, series_on_visit_change) fire on jobs UPDATE, bids INSERT and payments INSERT,
--   which no client writes directly: they run inside a guarded call, whose lock they take again at
--   once, or with no uid (the service key, a timer), which takes none.
--
-- WHAT CHANGES.
-- 1. require_active_caller(), restated from 20261116400500_active_account_rule.sql: after the mark,
--    lock_account(caller, shared); then the reads. VOLATILE (was stable): a volatile function takes a
--    fresh snapshot for each statement, so a read after the wait sees the ban or the deletion that
--    committed meanwhile (a stable one would read with the snapshot taken before the wait). A deleted
--    account is answered 'account_inactive' even when it was suspended before it was deleted.
-- 2. current_user_is_banned(), restated from 20260901000000_baseline.sql: false for a deleted account.
-- 3. accept_offer(uuid), restated from 20261116400500_active_account_rule.sql: under the job and offer
--    locks, before the accepted-offer shortcut, an accepted offer on a cancelled job is refused with
--    'This job was cancelled, so this offer can no longer be accepted.' (a worker who retries from a
--    stale screen is no longer told he is hired). A hire that stands still answers with its job.
--
-- Additive under scripts/staging-scan.sh: no DROP, no top-level UPDATE or DELETE, no DO block.

begin;

-- 1. The guard: the caller's account lock, then the reads; deleted before suspended.
create or replace function public.require_active_caller()
returns void
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $function$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    -- A token that says "authenticated" but names nobody is refused; any other caller with no uid
    -- (cron, triggers, the service key) goes on to the function's own checks.
    if auth.role() = 'authenticated' then
      raise exception using
        errcode = 'P0001',
        message = 'This account is no longer active.',
        hint = 'account_inactive';
    end if;
    return;
  end if;

  -- C5: the mark delete_my_account sets for its own uid, and only for that uid.
  if current_setting('brazos.inactive_ok', true) = v_uid::text then
    return;
  end if;

  -- S3: the caller's account lock, shared, before the account is read. A ban or a deletion of this
  -- account holds it exclusive: this call waits for it to commit, and the reads below (a fresh
  -- snapshot each, this function being volatile) see it.
  perform public.lock_account(v_uid, true);

  if public.is_profile_active(v_uid) then
    return;
  end if;

  -- S3: a deleted account is no longer active, also when it was suspended before it was deleted.
  if exists (select 1 from public.profiles p
              where p.id = v_uid and p.deleted_at is null and coalesce(p.banned, false)) then
    raise exception using
      errcode = 'P0001',
      message = 'This account has been suspended for violating the Brazos community rules. Contact support if you think this is a mistake.',
      hint = 'account_suspended';
  end if;

  -- Deleted, or no profile row at all.
  raise exception using
    errcode = 'P0001',
    message = 'This account is no longer active.',
    hint = 'account_inactive';
end;
$function$;

revoke all on function public.require_active_caller() from public, anon, authenticated;

comment on function public.require_active_caller() is
  'active_account_rule: the guard, the first statement of every client-executable definer function except the eleven exempt ones (test 475, 2a). Refuses a banned caller (hint account_suspended), a deleted caller or one with no profile row, and a token with role authenticated and no sub (hint account_inactive). Any other null uid passes; so does the caller whose own uid delete_my_account marked in brazos.inactive_ok. No client may call it directly. S3 (account_state_lock): it takes the caller''s account lock (lock_account, shared) before it reads the account, and is volatile, so a call that waited for a ban or a deletion of its caller reads what committed; a deleted account is answered account_inactive even when it was suspended first.';

-- 2. The app's own question: suspended, and not deleted.
create or replace function public.current_user_is_banned()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $function$
  select coalesce(
    (select coalesce(p.banned, false) and p.deleted_at is null from public.profiles p where p.id = auth.uid()),
    false
  );
$function$;

revoke all on function public.current_user_is_banned() from public, anon, service_role;
grant execute on function public.current_user_is_banned() to authenticated;

comment on function public.current_user_is_banned() is
  'True when the signed-in account is suspended and not deleted (S3, account_state_lock: a deleted account is no longer active, even when it was suspended first, so it reads false, as the guard answers it account_inactive). Exempt from the guard: a suspended caller may ask.';

-- 3. accept_offer(): accepting again after the job was cancelled says so.
CREATE OR REPLACE FUNCTION public.accept_offer(p_offer_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor uuid := auth.uid();
  v_offer public.job_offers;
  v_job public.jobs;
  v_customer uuid;
  v_worker uuid;
begin
  perform public.require_active_caller();
  if v_actor is null or not public.is_active_user() then
    raise exception 'Active authentication required';
  end if;

  -- LOCK ORDER: the two accounts (A8-02), then jobs, THEN job_offers — phase46's rule, unchanged.
  select job_id, customer_id, worker_id into v_job.id, v_customer, v_worker
  from public.job_offers where id = p_offer_id;
  if v_job.id is null then
    raise exception 'Offer not found';
  end if;

  -- A8-02: a ban or a deletion of either party takes the same lock exclusive, so it waits for this
  -- accept or this accept waits for it. The caller is checked again after the wait, with the guard's
  -- own refusal; the other party's activity is checked after the row locks, as before.
  perform public.lock_account(least(v_customer, v_worker), true);
  perform public.lock_account(greatest(v_customer, v_worker), true);
  perform public.require_active_caller();

  select * into v_job from public.jobs where id = v_job.id for update;
  if not found then
    raise exception 'Job not found';
  end if;

  select * into v_offer from public.job_offers where id = p_offer_id for update;
  if not found or v_actor not in (v_offer.customer_id, v_offer.worker_id) then
    raise exception 'Offer not found';
  end if;

  -- S3: accepting again after the job was cancelled is refused with a sentence; a hire that stands
  -- still answers with its job. Read under the job and offer locks above.
  if v_offer.status = 'accepted' and v_job.status = 'cancelled' then
    raise exception 'This job was cancelled, so this offer can no longer be accepted.';
  end if;
  if v_offer.status = 'accepted' then
    return v_offer.job_id;
  end if;
  -- >>> post_window: a NEW acceptance is refused once the booked window has ended (an undated
  -- job has no cutoff), so a fresh hire always has the 24 hours before the no-show close. A7-09:
  -- read with the clock NOW, after the locks above were granted, not the transaction's start.
  if public.job_window_over(v_job.scheduled_date, v_job.arrival_end_hour, clock_timestamp()) then
    -- A7-03: the sentence says what the one who tapped can do next.
    if v_actor = v_offer.worker_id then
      raise exception 'This job''s booked time has passed, so it can no longer be accepted. Ask the customer to post it again with a new time.';
    end if;
    raise exception 'This job''s booked time has passed, so it can no longer be accepted. Post it again with a new time.';
  end if;
  -- <<< post_window
  -- Phase 50: a lapsed offer cannot win, however fast the tap after the
  -- deadline. Flipped first so the row records expired, not a failed accept.
  if public.expire_offer_if_stale(v_offer) then
    raise exception 'This offer has expired and can no longer be accepted';
  end if;
  if v_offer.status <> 'pending' then
    raise exception 'This offer is no longer open';
  end if;
  if v_offer.awaiting_id is distinct from v_actor then
    raise exception 'It is not your turn to respond to this offer';
  end if;
  if not public.job_request_parties_ok(v_offer.customer_id, v_offer.worker_id) then
    raise exception 'This offer cannot be accepted';
  end if;
  if not public.is_profile_active(v_offer.worker_id) then
    raise exception 'Worker is not available';
  end if;
  -- B11: the worker of the offer must be able to be paid, whoever accepts.
  if not public.worker_payouts_ready(v_offer.worker_id) then
    if v_actor = v_offer.worker_id then
      raise exception 'Finish payout set-up before you accept. Open Profile, then Earnings & payouts.';
    end if;
    raise exception 'This worker cannot be paid yet, so they cannot be hired. Choose another worker, or try again later.';
  end if;
  if v_offer.job_id <> v_job.id then
    raise exception 'Offer no longer belongs to this job';
  end if;
  if v_job.accepted_offer_id is not null or v_job.assigned_worker_id is not null then
    raise exception 'This job has already been assigned';
  end if;
  if v_offer.offer_type = 'marketplace_bid' and v_job.status <> 'open' then
    raise exception 'This job no longer accepts offers';
  end if;
  if v_offer.offer_type = 'direct_offer' and v_job.status <> 'draft' then
    raise exception 'This job no longer accepts offers';
  end if;

  update public.job_offers
     set status = 'accepted', awaiting_id = null, updated_at = now()
   where id = p_offer_id;

  -- Phase 50: siblings that had already lapsed record expired; only genuinely
  -- live rivals record superseded. Under the job lock, so atomic either way.
  update public.job_offers
     set status = 'expired', awaiting_id = null, updated_at = now()
   where job_id = v_offer.job_id
     and id <> p_offer_id
     and status = 'pending'
     and expires_at is not null
     and expires_at <= now();

  update public.job_offers
     set status = 'superseded', awaiting_id = null, updated_at = now()
   where job_id = v_offer.job_id
     and id <> p_offer_id
     and status = 'pending';

  update public.jobs
     set status = 'assigned'::public.job_status,
         assigned_worker_id = v_offer.worker_id,
         accepted_offer_id = v_offer.id,
         final_amount_cents = v_offer.amount_cents
   where id = v_offer.job_id;

  perform public.offer_post_event(
    p_offer_id, v_offer.root_offer_id, v_actor, 'accepted', v_offer.amount_cents
  );

  return v_offer.job_id;
end;
$function$;

revoke all on function public.accept_offer(uuid) from public, anon, authenticated, service_role;
grant execute on function public.accept_offer(uuid) to authenticated;

-- (no comment on public.accept_offer(uuid))

commit;
