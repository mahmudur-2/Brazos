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
--      parties, lower id then higher, AFTER step 1, so a caller who is the higher id takes his own
--      first; create_offer: the worker of a direct offer, after the caller; set_payment_customer and
--      set_payment_account: the account they write for);
--      exclusive only in ban_user() and unban_user() (the target, after their caller's step 1),
--      delete_my_account() (itself, first; exempt from the guard) and repair_suspended_jobs()
--      (migration time only); none of them asks for another account lock after its exclusive one;
--   3. job rows (by id when there are several);
--   4. payment rows;
--   5. job_offers, job_disputes and the other rows.
--   Deadlocks: a shared request waits on an exclusive holder, or behind an exclusive request already
--   waiting for that account; an exclusive holder then waits only on rows; a caller waiting on an
--   account lock holds no row yet (steps 1 and 2 come first). So only two cycles can form: (i) two
--   callers that take the same two shared locks in opposite order while both accounts are being
--   banned or deleted form a queue cycle; Postgres's deadlock check reorders that queue after
--   deadlock_timeout (1 s here) and raises nothing; (ii) the key is (400500, hashtext(id)), 32 bits:
--   two accounts can share one (about 1.2% for any pair at 10,000 accounts; about 0.0005% that one of
--   two admins shares one with anybody); an admin who shares his key with the target and sends two
--   bans of that target at once gets one 40P01, rolled back whole, while the other ban goes through;
--   two unrelated accounts that share a key only wait for each other's ban or deletion. Every wait is
--   short: a ban or a deletion holds the lock for milliseconds (4 ms in the two-session run), and
--   PostgREST's roles end any wait with an error after 8 s (authenticator lock_timeout and
--   authenticated statement_timeout, as the local stack sets them). The
--   four trigger functions that reach a guarded function (notify_on_bid, snapshot_job_agreement,
--   enforce_tip_ceiling, series_on_visit_change) fire on jobs UPDATE, bids INSERT and payments INSERT,
--   which no client writes directly: they run inside a guarded call, whose lock they take again at
--   once, or with no uid (the service key, a timer), which takes none.
--
-- WHAT CHANGES.
-- 1. require_active_caller(), restated from 20261116400500_active_account_rule.sql: after the mark,
--    lock_account(caller, shared); then the reads. VOLATILE (was stable): a volatile function takes a
--    fresh snapshot for each statement, so a read after the wait sees the ban or the deletion that
--    committed meanwhile (a stable one would read with the snapshot taken before the wait); it reads
--    the account in ONE statement (one snapshot), so no change between two reads can split it. A deleted
--    account is answered 'account_inactive' even when it was suspended before it was deleted.
-- 2. current_user_is_banned(), restated from 20260901000000_baseline.sql: false for a deleted account.
-- 3. accept_offer(uuid), restated from 20261116400500_active_account_rule.sql: under the job and offer
--    locks, before the accepted-offer shortcut, an accepted offer on a cancelled job is refused with
--    'This job was cancelled, so this offer can no longer be accepted.' (a worker who retries from a
--    stale screen is no longer told he is hired). A hire that stands still answers with its job. S3
--    review: a caller who is not a party of the offer is refused ('Offer not found', as before) right
--    after the plain read, before any account or row lock.
-- 4. create_offer(...), restated from 20261116400500_active_account_rule.sql: a direct offer takes the
--    worker's account lock, shared, after its argument checks and before it reads the worker or locks
--    any row, so an offer and a ban or a deletion of the worker take turns: the offer then reads
--    the worker afresh, or the ban settles the offer. A bid needs no new lock: it reads the job for
--    share, which the ban of its customer locks for update.
-- 5. ban_user(uuid,uuid), restated from 20261128040000_admin_decision_exact.sql (20261128050000 does not
--    restate it): a call that names no account is refused ('Choose an account to suspend.'); after the
--    job locks and the unfinished-job refusal, an admin may not suspend a person with whom a job of his
--    still has money that is not settled (payment_unsettled_for) or an open issue report ('You have a
--    job with this person whose money is not settled yet, so you cannot suspend them. Ask your
--    developer.'); then the target's unpaid tips, as the worker or as the customer, are voided, so a tip
--    sheet opened before the ban cannot be paid: a row with an intent goes to intents_to_cancel, and a
--    charge that lands anyway is refunded in full (funded_after_void, 20261128030000). A tip already
--    held keeps its way (a ban never claws back).
-- 6. set_payment_account(uuid,text), restated from 20260915000000_connect_onboarding.sql (service role,
--    connect-onboarding): the account lock, shared, then a suspended or deleted account is refused
--    ('set_payment_account: the account is not active'; the person sees connect-onboarding's own
--    'Could not start payout setup.'), so a payout set-up admitted just before a ban or a deletion
--    saves no payout account after it.
-- 7. unban_user(uuid), restated from 20261116400500_active_account_rule.sql: the account lock, exclusive,
--    after the admin check (an unban and a guarded call of the same person take turns, so the guard's
--    read cannot be split by an unban); and an unban that would make a held payment's automatic
--    approval deadline already past (customer_suspended_hold: the customer was suspended after the work
--    was marked complete, and the review window ended meanwhile) is refused ('This person has a finished
--    job whose payment waits for a decision. Decide it on Needs Attention first, then unsuspend them.'):
--    the next sweep would otherwise release it at once, with no person deciding. The deadline is
--    auto_approval_deadline itself, read after the unban's own update. What an unban of a deleted
--    account does is unchanged.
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
  v_active boolean;
  v_suspended boolean;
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

  -- S3: both answers in ONE statement, so one snapshot: a state change that commits between two reads
  -- cannot make an active or a just-unsuspended caller read as deleted. A deleted account is no longer
  -- active, also when it was suspended before it was deleted.
  select public.is_profile_active(v_uid),
         exists (select 1 from public.profiles p
                  where p.id = v_uid and p.deleted_at is null and coalesce(p.banned, false))
    into v_active, v_suspended;

  if v_active then
    return;
  end if;

  if v_suspended then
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
  -- S3 review: a caller who is not a party is refused here, before any account or row lock (the same
  -- check runs again under the locks below).
  if v_job.id is null or v_actor not in (v_customer, v_worker) then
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

-- 4. create_offer(): a direct offer takes the worker's account lock too.
CREATE OR REPLACE FUNCTION public.create_offer(p_amount_cents integer, p_job_id uuid DEFAULT NULL::uuid, p_message text DEFAULT NULL::text, p_worker_id uuid DEFAULT NULL::uuid, p_title text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_category text DEFAULT NULL::text, p_location text DEFAULT NULL::text, p_photos jsonb DEFAULT '[]'::jsonb, p_videos jsonb DEFAULT '[]'::jsonb, p_lat double precision DEFAULT NULL::double precision, p_lng double precision DEFAULT NULL::double precision, p_thread_job_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor uuid := auth.uid();
  v_job public.jobs;
  v_customer uuid;
  v_worker uuid;
  v_type public.offer_type;
  v_target_job uuid;
  v_awaiting uuid;
  v_offer_id uuid := gen_random_uuid();
  v_thread uuid;
  v_direct uuid;
  v_stale public.job_offers;
begin
  perform public.require_active_caller();
  if v_actor is null or not public.is_active_user() then
    raise exception 'Active authentication required';
  end if;
  if p_amount_cents is null or p_amount_cents <= 0 then
    raise exception 'Enter an amount greater than zero';
  end if;
  if p_job_id is not null and p_worker_id is not null then
    raise exception 'Send either a bid on a job or an offer to a worker, not both';
  end if;
  if length(coalesce(p_message, '')) > 500 then
    raise exception 'Message is too long';
  end if;
  -- >>> post_window: a direct offer makes a new job (its draft), so it waits while posting is paused.
  if p_job_id is null and public.posting_paused() then
    raise exception 'Posting is paused right now. Please try again shortly.';
  end if;
  -- <<< post_window

  -- S3: a direct offer's worker: the account lock, shared, before the worker is read and before any
  -- row lock (the caller's own was taken by the guard). A ban or a deletion of the worker holds it
  -- exclusive: this offer waits for it and then reads the worker afresh ('This offer cannot be sent'),
  -- or the ban or the deletion waits for this offer and then settles it.
  if p_worker_id is not null then
    perform public.lock_account(p_worker_id, true);
  end if;

  if p_job_id is not null then
    ---------------------------------------------------------------- marketplace
    select * into v_job from public.jobs where id = p_job_id for share;
    if not found
       or v_job.status <> 'open'
       or v_job.visibility <> 'open_market' then
      raise exception 'Job is not open';
    end if;
    if v_job.client_id = v_actor then
      raise exception 'A client cannot bid on their own job';
    end if;
    if public.is_blocked_between(v_actor, v_job.client_id) then
      raise exception 'Bid is not allowed';
    end if;
    -- B11: the bidder is the worker of the offer; a worker who cannot be paid cannot bid.
    if not public.worker_payouts_ready(v_actor) then
      raise exception 'Finish payout set-up before you send an offer. Open Profile, then Earnings & payouts.';
    end if;

    -- Phase 50: a lapsed previous chain must not block the re-bid the
    -- one-active-chain rule promises. Flip it before the unique index sees
    -- the new root.
    for v_stale in
      select * from public.job_offers o
      where o.job_id = p_job_id and o.worker_id = v_actor
        and o.status = 'pending'
        and o.expires_at is not null and o.expires_at <= now()
      for update
    loop
      perform public.expire_offer_if_stale(v_stale);
    end loop;

    v_type := 'marketplace_bid';
    v_target_job := v_job.id;
    v_customer := v_job.client_id;
    v_worker := v_actor;
    v_awaiting := v_job.client_id;

    -- >>> phase61: the chain's thread identity. The pair thread already
    -- exists (phase52's trigger), so this is a get-or-create lookup, not a
    -- new thread population. v_thread stays NULL: see the header for why a
    -- marketplace chain must NOT bind to a job thread.
    v_direct := public.ensure_direct_thread(v_customer, v_worker);
    -- <<< phase61

  else
    -------------------------------------------------------------- direct offer
    if p_worker_id is null then
      raise exception 'Choose a worker to send this offer to';
    end if;
    if p_worker_id = v_actor then
      raise exception 'You cannot send an offer to yourself';
    end if;
    if not exists (select 1 from public.profiles p where p.id = p_worker_id) then
      raise exception 'That person is no longer available';
    end if;
    if not public.job_request_parties_ok(v_actor, p_worker_id) then
      raise exception 'This offer cannot be sent';
    end if;
    if length(btrim(coalesce(p_title, ''))) not between 1 and 80 then
      raise exception 'Title must be between 1 and 80 characters';
    end if;
    if length(btrim(coalesce(p_description, ''))) > 500 then
      raise exception 'Description must be 500 characters or fewer';
    end if;
    if p_category is null then
      raise exception 'Choose a category';
    end if;
    if jsonb_typeof(coalesce(p_photos, '[]'::jsonb)) <> 'array'
       or jsonb_array_length(coalesce(p_photos, '[]'::jsonb)) > 5 then
      raise exception 'Photos must be an array with at most 5 entries';
    end if;
    if exists (
      select 1 from jsonb_array_elements(coalesce(p_photos, '[]'::jsonb)) as photo(value)
      where jsonb_typeof(photo.value) <> 'string' or length(photo.value #>> '{}') > 2048
    ) then
      raise exception 'Each photo must be a valid URL or storage reference';
    end if;
    if jsonb_typeof(coalesce(p_videos, '[]'::jsonb)) <> 'array'
       or jsonb_array_length(coalesce(p_videos, '[]'::jsonb)) > 2 then
      raise exception 'Videos must be an array with at most 2 entries';
    end if;
    if exists (
      select 1 from jsonb_array_elements(coalesce(p_videos, '[]'::jsonb)) as video(value)
      where jsonb_typeof(video.value) <> 'string' or length(video.value #>> '{}') > 2048
    ) then
      raise exception 'Each video must be a valid URL or storage reference';
    end if;
    if (p_lat is null) <> (p_lng is null)
       or (p_lat is not null and (p_lat not between -90 and 90 or p_lng not between -180 and 180)) then
      raise exception 'Coordinates are invalid';
    end if;

    -- Phase 50: same lapsed-chain sweep for the per-pair direct cap.
    for v_stale in
      select * from public.job_offers o
      where o.customer_id = v_actor and o.worker_id = p_worker_id
        and o.offer_type = 'direct_offer'
        and o.status = 'pending'
        and o.expires_at is not null and o.expires_at <= now()
      for update
    loop
      perform public.expire_offer_if_stale(v_stale);
    end loop;

    v_type := 'direct_offer';
    v_customer := v_actor;
    v_worker := p_worker_id;
    v_awaiting := p_worker_id;

    v_target_job := gen_random_uuid();
    insert into public.jobs (
      id, client_id, title, description, category, location,
      budget_cents, status, visibility, photos, videos
    )
    values (
      v_target_job, v_actor, btrim(p_title), coalesce(btrim(p_description), ''),
      p_category::public.job_category, p_location,
      p_amount_cents, 'draft'::public.job_status, 'direct'::public.job_visibility,
      coalesce(p_photos, '[]'::jsonb), coalesce(p_videos, '[]'::jsonb)
    );

    if p_lat is not null then
      insert into public.job_locations (job_id, lat, lng)
      values (v_target_job, p_lat, p_lng);
    end if;

    if p_thread_job_id is not null then
      select j.id into v_thread
      from public.jobs j
      where j.id = p_thread_job_id
        and j.client_id = v_actor
        and j.assigned_worker_id = p_worker_id;
    end if;
    if v_thread is null then
      select j.id into v_thread
      from public.jobs j
      where j.client_id = v_actor
        and j.assigned_worker_id = p_worker_id
        and j.status = 'completed'
      order by j.created_at desc
      limit 1;
    end if;
    if v_thread is null then
      v_direct := public.ensure_direct_thread(v_actor, p_worker_id);
    end if;
  end if;

  insert into public.job_offers (
    id, job_id, offer_type, parent_offer_id, root_offer_id,
    customer_id, worker_id, author_id, awaiting_id,
    amount_cents, message, status
  )
  values (
    v_offer_id, v_target_job, v_type, null, v_offer_id,
    v_customer, v_worker, v_actor, v_awaiting,
    p_amount_cents, nullif(btrim(coalesce(p_message, '')), ''), 'pending'
  );

  -- >>> phase61: was `if v_type = 'direct_offer' then` — the root message is
  -- what gives a chain its thread identity, and both kinds need one now.
  -- Exactly one of v_thread / v_direct is set on either path, which is what
  -- the messages_one_thread XOR constraint (phase36:87-98) requires.
  insert into public.messages (
    job_id, direct_thread_id, sender_id, content,
    job_offer_id, request_event, request_amount_cents
  )
  values (v_thread, v_direct, v_actor, '', v_offer_id, 'created', p_amount_cents);
  -- <<< phase61

  return v_offer_id;
exception
  when unique_violation then
    raise exception 'You already have a live offer open here. Settle it before sending another.';
end;
$function$;

revoke all on function public.create_offer(integer,uuid,text,uuid,text,text,text,text,jsonb,jsonb,double precision,double precision,uuid) from public, anon, authenticated, service_role;
grant execute on function public.create_offer(integer,uuid,text,uuid,text,text,text,text,jsonb,jsonb,double precision,double precision,uuid) to authenticated;

-- (no comment on public.create_offer(integer,uuid,text,uuid,text,text,text,text,jsonb,jsonb,double precision,double precision,uuid))

-- 5. ban_user(): an account named; no suspension of the other party of the admin's own unsettled job;
--    the suspended account's unpaid tips voided.
CREATE OR REPLACE FUNCTION public.ban_user(p_target uuid, p_report_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_job record;
  v_other uuid;
  v_jobs uuid[] := '{}';
  v_i integer;
begin
  perform public.require_active_caller();
  -- A3: only an ACTIVE admin.
  if not public.current_user_is_admin() then
    raise exception 'Only admins may ban users';
  end if;
  -- S3 (account_state_lock): a suspension names an account (the report alone suspends nobody).
  if p_target is null then
    raise exception 'Choose an account to suspend.';
  end if;
  -- S4-10: never the caller's own account, never an admin account.
  if p_target = auth.uid()
     or exists (select 1 from public.profiles p where p.id = p_target and coalesce(p.is_admin, false)) then
    raise exception 'An admin account cannot be banned in the app.';
  end if;

  -- A8-02: the account lock, exclusive, before any row lock. An accept that names this account
  -- (accept_offer() takes it shared) waits for this ban, or this ban waits for that accept.
  perform public.lock_account(p_target, false);

  -- Every job of the account, locked next: delete_my_account()'s order (jobs, then payments).
  perform 1
  from public.jobs
  where client_id = p_target or assigned_worker_id = p_target
  order by id
  for update;

  -- S5 (P2-02): never a person the caller has a hired or started job with. The suspension would
  -- refund that job in full to its customer (Terms section 12), the admin included; the admin cancels
  -- his own job first, by its own rules. Read after the locks, so the set cannot change.
  if exists (select 1 from public.jobs j
              where j.status in ('assigned', 'in_progress')
                and ((j.client_id = p_target and j.assigned_worker_id = auth.uid())
                     or (j.assigned_worker_id = p_target and j.client_id = auth.uid()))) then
    raise exception 'You have an unfinished job with this person, so you cannot suspend them. Cancel your job with them first.';
  end if;
  -- S3 (account_state_lock): nor a person with whom a job of the caller still has money that is not
  -- settled (payment_unsettled_for, the one rule account deletion reads) or an open issue report: the
  -- suspension would stop the customer's report and the automatic approval (customer_suspended_hold),
  -- and the admin may not decide his own job. Read under the job locks above.
  if exists (select 1 from public.jobs j
              where ((j.client_id = p_target and j.assigned_worker_id = auth.uid())
                     or (j.assigned_worker_id = p_target and j.client_id = auth.uid()))
                and (exists (select 1 from public.payments p
                              where p.job_id = j.id and public.payment_unsettled_for(p, p_target))
                     or exists (select 1 from public.job_disputes d
                                 where d.job_id = j.id and d.status = 'open'))) then
    raise exception 'You have a job with this person whose money is not settled yet, so you cannot suspend them. Ask your developer.';
  end if;

  -- S3 (account_state_lock): the unpaid tips this account would receive or pay are voided, as no new
  -- tip may reach a suspended worker (begin_tip_payment) and a suspended customer may not act, so a tip
  -- sheet opened before this ban cannot be paid: a row with an intent goes to the cancel queue
  -- (intents_to_cancel), and a charge that lands anyway is refunded in full (funded_after_void). Under
  -- the job locks above (each tip's job is a job of this account): jobs, then payments.
  update public.payments
     set status = 'voided',
         last_error = case when payee_id = p_target then 'worker suspended before the tip was paid'
                           else 'customer suspended before the tip was paid' end,
         updated_at = now()
   where kind = 'tip' and status = 'unfunded' and (payee_id = p_target or payer_id = p_target);

  -- A8-01 (Terms section 12): every unfinished job of the account is cancelled through the one cancel
  -- path's account_suspended mode, the account as actor: the customer's open, hired or started job,
  -- the worker's hired or started job. A draft or a done job is not touched. The money keeps its rule
  -- there (cancel_job_core()): a ban never claws back money that already has a direction.
  for v_job in
    select j.id, j.client_id, j.assigned_worker_id
    from public.jobs j
    where (j.client_id = p_target and j.status in ('open', 'assigned', 'in_progress'))
       or (j.assigned_worker_id = p_target and j.client_id is distinct from p_target
           and j.status in ('assigned', 'in_progress'))
    order by j.id
  loop
    perform public.cancel_job_core(v_job.id, 'account_suspended', p_target);
    v_other := case when v_job.client_id = p_target then v_job.assigned_worker_id else v_job.client_id end;
    if v_other is not null then
      v_jobs := v_jobs || v_job.id;
    end if;
  end loop;

  -- The offers still open on other people's jobs (the cancellations above settled the ones on the
  -- jobs they cancelled, through jobs_settle_offers_on_cancel), so no Accept waits on this account.
  perform public.settle_offers_of_suspended(p_target);

  -- B1: the profiles_ban_record_sign_in_phone trigger records the sign-in phone on this UPDATE.
  update public.profiles set banned = true where id = p_target;

  -- The thread line on each job this ban cancelled, as before. There's no system-sender concept in
  -- `messages`, so it is attributed to the banned user and lands as an INBOUND message for the
  -- person being told.
  for v_i in 1 .. coalesce(array_length(v_jobs, 1), 0) loop
    insert into public.messages (job_id, sender_id, content)
    values (
      v_jobs[v_i],
      p_target,
      'This job was cancelled automatically because this account was suspended by Brazos.'
    );
  end loop;

  -- No push reaches the banned person's devices.
  update public.push_tokens
     set active = false
   where user_id = p_target
     and active;

  if p_report_id is not null then
    update public.reports set status = 'actioned' where id = p_report_id;
  end if;
end;
$function$;

revoke all on function public.ban_user(uuid,uuid) from public, anon, authenticated, service_role;
grant execute on function public.ban_user(uuid,uuid) to authenticated;

comment on function public.ban_user(uuid,uuid) is
  'Admin only (an ACTIVE admin, current_user_is_admin(); A3); never an admin account, the caller''s own included (S4-10). ban_switch (S4-01): takes the account lock (lock_account, exclusive; A8-02), locks the account''s jobs, then (S5, P2-02) refuses a target the caller has a hired or started job with (''You have an unfinished job with this person, so you cannot suspend them. Cancel your job with them first.''; nothing changes), then (A8-01, Terms section 12) cancels every unfinished one through cancel_job_core() in its account_suspended mode, the account as actor: its open, hired or started jobs as customer and its hired or started jobs as worker are always cancelled, cancelled_at stamped, cancelled_by and cancel_reason null; a checkout never finished is voided as cancel_job() voids it, an undirected held payment is refunded in full (refund_reason account_suspended) except on its started job as customer, where the held row is left undirected for the operator (A11 review 2), and a payment that already has a direction keeps it (a ban never claws money back); the other party gets one jobs notice. Then its other pending offers are settled (settle_offers_of_suspended), then the account is banned (the profiles_ban_record_sign_in_phone trigger records the sign-in phone; B1), the thread on each cancelled job that has another party gets its line, its push tokens are switched off, and the report is actioned. No sign-in ban: auth.users is not touched. S3 (account_state_lock): a call that names no account is refused (''Choose an account to suspend.''); after the job locks and that refusal, a target with whom a job of the caller still has money not settled (payment_unsettled_for) or an open issue report is refused (''You have a job with this person whose money is not settled yet, so you cannot suspend them. Ask your developer.''; nothing changes); then the account''s unpaid tips, as the worker or as the customer (kind tip, status unfunded), are voided (last_error worker suspended before the tip was paid, or customer suspended before the tip was paid): a row with an intent goes to intents_to_cancel, and a charge that lands anyway is refunded in full (funded_after_void).';


-- 6. set_payment_account(): under the account lock, never for a suspended or deleted account.
create or replace function public.set_payment_account(p_user_id uuid, p_account_id text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_effective text;
begin
  if p_user_id is null or coalesce(p_account_id, '') = '' then
    raise exception 'set_payment_account: user id and account id are required';
  end if;

  -- S3 (account_state_lock): the account lock, shared, before the account is read and before any row
  -- lock (set_payment_customer's order). A ban or a deletion holds it exclusive: this save waits for it
  -- and then refuses, or the ban or the deletion waits for this save. A suspended or deleted account
  -- gets no payout account; connect-onboarding answers its own error. The account the provider made
  -- for it stays at Stripe, unused.
  perform public.lock_account(p_user_id, true);
  if not exists (select 1 from public.profiles p
                  where p.id = p_user_id and not coalesce(p.banned, false) and p.deleted_at is null) then
    raise exception 'set_payment_account: the account is not active';
  end if;

  -- FIRST WRITER WINS, and the winner is what comes back. Two taps on "Set up
  -- payouts" can both reach the provider before either stores anything (the
  -- provider idempotency key on the create call makes that the same account
  -- inside its window, but not beyond it); coalesce keeps the reference that
  -- is already recorded and returns it, so the caller mints the onboarding
  -- link for the stored account rather than the one it happened to create.
  -- Nothing here is monetary and nothing is overwritten.
  insert into public.payment_accounts as a (user_id, stripe_account_id)
  values (p_user_id, p_account_id)
  on conflict (user_id) do update
     set stripe_account_id = coalesce(a.stripe_account_id, excluded.stripe_account_id),
         updated_at = now()
  returning a.stripe_account_id into v_effective;

  return v_effective;
end;
$$;
revoke all on function public.set_payment_account(uuid, text) from public, anon, authenticated;
grant execute on function public.set_payment_account(uuid, text) to service_role;
comment on function public.set_payment_account(uuid, text) is
  'service_role only (R5b connect-onboarding): stores this user''s provider account id once and returns the EFFECTIVE one. An id already recorded is never overwritten, so a race between two onboarding taps converges on a single account rather than orphaning one. S3 (account_state_lock): it takes the account lock (lock_account, shared) before it reads the account, and refuses a suspended or deleted account (''set_payment_account: the account is not active''), writing nothing.';


-- 7. unban_user(): under the account lock, and never an unban that would release a held payment at once.
CREATE OR REPLACE FUNCTION public.unban_user(p_target uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_held uuid[];
begin
  perform public.require_active_caller();
  if not public.current_user_is_admin() then
    raise exception 'Only admins may unban users';
  end if;

  -- S3 (account_state_lock): the account lock, exclusive, before any row is read or written, as a ban
  -- and a deletion take it: an unban and a guarded call of the same person take turns.
  perform public.lock_account(p_target, false);

  -- S3: the done jobs of this customer whose payment is held for an admin's decision because of the
  -- suspension (customer_suspended_hold, 20261128050000).
  select array_agg(j.id order by j.id) into v_held
    from public.jobs j
    join public.payments p on p.job_id = j.id
   where j.client_id = p_target
     and public.customer_suspended_hold(j, p);

  update public.profiles set banned = false where id = p_target;

  -- S3: read after the update, auto_approval_deadline (the one rule) answers as for an active customer.
  -- A deadline already past would release the payment at the next sweep, with no person deciding: the
  -- unban is refused and the update above rolls back. A deadline still ahead is the customer's review
  -- window again, so the unban goes through.
  if exists (select 1 from unnest(coalesce(v_held, '{}'::uuid[])) as h(id)
              where public.auto_approval_deadline(h.id) <= now()) then
    raise exception 'This person has a finished job whose payment waits for a decision. Decide it on Needs Attention first, then unsuspend them.';
  end if;

  delete from public.banned_phones where banned_profile_id = p_target;
end;
$function$;

revoke all on function public.unban_user(uuid) from public, anon, authenticated, service_role;
grant execute on function public.unban_user(uuid) to authenticated;

comment on function public.unban_user(uuid) is
  'Admin only (an ACTIVE admin, current_user_is_admin(); A3). Lifts the ban and frees the account''s banned phone numbers. It does not bring back a job the ban cancelled, an offer it settled or a series the series sweep stopped; the push tokens come back on at the account''s next signed-in launch (register_push_token). S3 (account_state_lock): it takes the account lock (lock_account, exclusive) first, as a ban and a deletion do; and it is refused (''This person has a finished job whose payment waits for a decision. Decide it on Needs Attention first, then unsuspend them.'', nothing changes) while a done job of the account, as customer, has its payment held for a decision (customer_suspended_hold) whose automatic approval deadline would already be past once the account is active.';

commit;
