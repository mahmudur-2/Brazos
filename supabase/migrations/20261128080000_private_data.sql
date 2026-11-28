-- private_data — S8: a person sees another person's private data only when a job gives the right, and
-- the data of a deleted account does not stay readable.
--
-- R1. The proof of a finished job (the hired worker's completion photos and video, often the inside of
--     the customer's home) lived in the public bucket job-photos: anyone with a link could open it, a
--     losing bidder included (the job row carries the links). NEW private bucket job-proof: the app
--     uploads proof there as a storage:// reference and shows it through a signed link, as chat photos.
--     Who may read (and so sign): the job's customer and its hired worker. Who may add or remove: the
--     hired worker while the job is in progress, the rule job_photos_insert has. The restrictive
--     objects_active_* rules (active_account_rule) apply to this bucket too.
--     NOT HERE (BACKLOG): job_photos_insert keeps its completion branch, so installed builds made
--     before this file still finish a job; after the store build is on the phones, one small migration
--     closes it. Proof already in job-photos stays public until then.
-- R2. A profile photo could not be removed (no delete rule on avatars), and a deleted account's photo
--     stayed at its public link. NEW rule avatars_delete_own: a person removes the files of her own
--     avatars/<id>/ folder (objects_active_delete already lets a suspended account do it). NEW column
--     account_cleanups.files_done: the files step of a deleted account, done only when the settlements
--     timer (_shared/accountCleanup.ts) has emptied that folder and recorded it (NEW
--     record_account_files, service role only). claim_account_cleanups (made again, same argument)
--     also hands out a row whose files step is open, so accounts deleted before this file are cleaned
--     too, and names the account and the step. record_account_cleanup (restated): finished_at still
--     means "the customer step is done" (account_cleanup_attention reads it); while the files step is
--     open a try counts and keeps its reason, as a failed customer try does. delete_my_account and
--     account_cleanup_guard are unchanged. account_cleanup_attention (restated) also lists a files step
--     still open an hour after the deletion (code cleanup_files_open), so it reaches the owner's list.
--     avatars_insert and avatars_update (altered, their rules kept) take a file only one level deep
--     (<id>/<file>, the app's only path since its first build), the level the timer empties.
-- R4a. register_push_token (restated): the last write won, so a registration of the person who signed
--     out that landed after the next person's bound the shared phone back to her (her message previews
--     on his phone). Now a call whose token names a session (auth.jwt() ->> 'session_id', in every
--     token the sign-in service issues) that no longer exists in auth.sessions is refused with the
--     function's own "Not signed in". A call whose claims name no session is unchanged.
-- R3. Reputation facts follow the profile rule. recompute_profile_rating (restated) keeps the raw
--     totals profiles.rating_count and rating_avg at 0: they counted every review, a hidden or
--     blind-period one included, and every signed-in reader may read them. NOT HERE (BACKLOG): the
--     values stored before this file stay until that account's reviews change; revoking the two
--     columns from authenticated is a flagged statement. NEW profile_readable(uuid), the
--     profiles_hide_suspended rule without its tombstone branch, so a suspended or deleted account is
--     shown only to its past job partners; client_job_stats, worker_job_stats, profile_review_summaries,
--     profile_review_summary and profile_reviews (restated) answer for a person the caller may not see
--     as for an unknown id: no counts, no reviews.
-- R4b. A push claimed for a recipient went out even if, in the seconds before it left, the phone was
--     registered to the next person or the account was deleted (its message preview on his phone).
--     NEW push_targets_current(jsonb), service role only: send-push asks it right before each Expo
--     request which (recipient, token) pairs are still bound and on, and sends only those. A push
--     the provider has already accepted cannot be called back; this narrows the gap, it cannot close it.
-- R5. create_review (restated) said whether a job was unfinished, completed or past its review window
--     before it checked the caller: now a caller who is neither the job's customer nor its hired
--     worker gets "Completed job not found" whatever the job's state. A party's answers are unchanged.

begin;

-- 1. R1: the private bucket and its three rules.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('job-proof', 'job-proof', false, 26214400,
        array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'video/mp4', 'video/quicktime'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

create policy job_proof_read on storage.objects for select to authenticated using (
  bucket_id = 'job-proof'
  and exists (
    select 1
    from public.jobs j
    where j.id::text = (storage.foldername(objects.name))[1]
      and (j.client_id = auth.uid() or j.assigned_worker_id = auth.uid())
  )
);

create policy job_proof_insert on storage.objects for insert to authenticated with check (
  bucket_id = 'job-proof'
  and public.is_active_user()
  and exists (
    select 1
    from public.jobs j
    where j.id::text = (storage.foldername(objects.name))[1]
      and j.assigned_worker_id = auth.uid()
      and j.status = 'in_progress'
  )
);

create policy job_proof_delete on storage.objects for delete to authenticated using (
  bucket_id = 'job-proof'
  and exists (
    select 1
    from public.jobs j
    where j.id::text = (storage.foldername(objects.name))[1]
      and j.assigned_worker_id = auth.uid()
      and j.status = 'in_progress'
  )
);

-- 2. R2: removing one's own profile photo, and the files step of a deleted account.
create policy avatars_delete_own on storage.objects for delete to authenticated using (
  bucket_id = 'avatars'
  and (storage.foldername(name))[1] = (select auth.uid())::text
);
-- S8 review: a photo deeper than <id>/<file> would outlive the files step (the timer lists one level).
alter policy avatars_insert on storage.objects with check (
  bucket_id = 'avatars'
  and (storage.foldername(name))[1] = (auth.uid())::text
  and array_length(storage.foldername(name), 1) = 1
  and public.is_active_user()
);
alter policy avatars_update on storage.objects
  using (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = (auth.uid())::text
  )
  with check (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = (auth.uid())::text
    and array_length(storage.foldername(name), 1) = 1
    and public.is_active_user()
  );

alter table public.account_cleanups add column files_done boolean not null default false;
comment on column public.account_cleanups.files_done is
  'S8 R2 (private_data): the deleted account''s avatars/<id>/ folder is empty, seen by the settlements timer and recorded by record_account_files. Never goes back to false.';

drop function if exists public.claim_account_cleanups(integer);
create function public.claim_account_cleanups(p_limit integer)
returns table (id uuid, user_id uuid, stripe_customer_id text, customer_done boolean, files_done boolean)
language sql
volatile
security definer
set search_path = public, pg_temp
as $fn$
  with due as (
    select c.id
    from public.account_cleanups c
    where (c.finished_at is null or not c.files_done)
      and c.next_attempt_at <= now() + interval '1 minute'
    -- S8 review: unfinished rows first, so a files step that stays open never starves a fresh deletion.
    order by (c.finished_at is not null), c.next_attempt_at, c.id
    limit least(greatest(coalesce(p_limit, 0), 0), 10)
    for update skip locked
  ), leased as (
    -- A10 small fix (1): a true 10-minute lease. A row is due one minute early, so the lease adds
    -- that minute: the row is handed out again 10 minutes after this claim, never at 9.
    update public.account_cleanups c
       set next_attempt_at = now() + interval '10 minutes' + interval '1 minute'
      from due
     where c.id = due.id
    returning c.*
  )
  select l.id, l.user_id, l.stripe_customer_id, l.customer_done, l.files_done
  from leased l
  order by l.created_at, l.id;
$fn$;
revoke all on function public.claim_account_cleanups(integer) from public, anon, authenticated;
grant execute on function public.claim_account_cleanups(integer) to service_role;
comment on function public.claim_account_cleanups(integer) is
  'production-36h S1 M3, service_role only (process-settlements): up to 10 account_cleanups rows that are due (next_attempt_at at most one minute from now, so a 5-minute timer never skips one) and not finished or whose files step is open (S8 R2), unfinished rows first, then oldest first, for update skip locked, each leased for 10 minutes (next_attempt_at 10 minutes plus the early minute ahead, so no claim hands it out again before 10 minutes): the row id, the account, its Stripe customer id and whether each step is done.';

create or replace function public.record_account_cleanup(p_id uuid, p_customer boolean, p_error text)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_row public.account_cleanups;
begin
  update public.account_cleanups c
     set customer_done = c.customer_done or coalesce(p_customer, false)
   where c.id = p_id
  returning * into v_row;
  if not found then
    return;
  end if;

  if v_row.customer_done then
    update public.account_cleanups c
       set finished_at = coalesce(c.finished_at, now())
     where c.id = p_id;
  end if;
  if v_row.customer_done and v_row.files_done then
    update public.account_cleanups c
       set last_error = null
     where c.id = p_id;
  else
    update public.account_cleanups c
       set attempts = c.attempts + 1,
           last_error = left(coalesce(nullif(btrim(p_error), ''), 'no reason given'), 500),
           next_attempt_at = now() + case when now() - c.created_at < interval '1 hour'
                                          then interval '5 minutes' else interval '1 hour' end
     where c.id = p_id;
  end if;

  -- What Stripe no longer has, payment_accounts no longer names: only for this account's own row and
  -- its recorded id, so repeating it changes nothing. The payout account columns are not touched.
  if v_row.customer_done and v_row.stripe_customer_id is not null then
    update public.payment_accounts
       set stripe_customer_id = null, updated_at = now()
     where user_id = v_row.user_id and stripe_customer_id = v_row.stripe_customer_id;
  end if;
end
$fn$;
revoke all on function public.record_account_cleanup(uuid, boolean, text) from public, anon, authenticated;
grant execute on function public.record_account_cleanup(uuid, boolean, text) to service_role;
comment on function public.record_account_cleanup(uuid, boolean, text) is
  'production-36h S1 M3, service_role only (process-settlements): records one try of an account_cleanups row. The customer step reported done is done for good; reported not done, it keeps what it was. Customer done: finished_at (account_cleanup_attention lists only rows without it). Both steps done (S8 R2: files_done, record_account_files): last_error cleared. Otherwise attempts + 1, last_error (its first 500 characters; the caller writes a status and a code, never a secret) and the next try 5 minutes later in the first hour after the deletion, 1 hour later after that. Customer done: payment_accounts.stripe_customer_id is cleared, only while it still holds the recorded id. The payout account in payment_accounts is never touched.';

create function public.record_account_files(p_id uuid)
returns void
language sql
security definer
set search_path = public, pg_temp
as $fn$
  update public.account_cleanups
     set files_done = true,
         last_error = case when customer_done then null else last_error end
   where id = p_id;
$fn$;
revoke all on function public.record_account_files(uuid) from public, anon, authenticated;
grant execute on function public.record_account_files(uuid) to service_role;
comment on function public.record_account_files(uuid) is
  'S8 R2 (private_data), service_role only (process-settlements, _shared/accountCleanup.ts): the files step of one account_cleanups row is done: the settlements timer emptied the deleted account''s avatars/<id>/ folder through the Storage API and listed it empty. When the card step is done too, the row''s last error is cleared here (a record that fails after it cannot leave an old reason on a finished row).';

-- The owner's view (restated: the same columns; its first part word for word): a files step still
-- open an hour after the deletion is listed too, so the owner's Needs Attention list
-- (admin_attention_lines) and its notice show it.
create or replace view public.account_cleanup_attention as
select c.id,
       c.user_id,
       c.step_opened_at as since,
       'A deleted account''s Stripe customer is not deleted yet. The app tries again by itself. If this line stays, delete the customer named in the detail in the Stripe dashboard. If Stripe does not show that customer, ask your developer.'::text as reason,
       'Stripe customer ' || coalesce(c.stripe_customer_id, 'none') || '; last try: '
         || coalesce(c.last_error, 'none recorded yet') as detail,
       c.attempts,
       'cleanup_customer_open'::text as code,
       'stripe'::text as finish
from public.account_cleanups c
where c.finished_at is null
  and c.step_opened_at <= now() - interval '1 hour'
union all
select c.id,
       c.user_id,
       c.created_at as since,
       'A deleted account''s profile photo is not removed from storage yet. The app tries again by itself. If this line stays, ask your developer.'::text as reason,
       'Profile photo folder; last try: ' || coalesce(c.last_error, 'none recorded yet') as detail,
       c.attempts,
       'cleanup_files_open'::text as code,
       'developer'::text as finish
from public.account_cleanups c
where not c.files_done
  and c.created_at <= now() - interval '1 hour';
revoke all on table public.account_cleanup_attention from public, anon, authenticated, service_role;
grant select on table public.account_cleanup_attention to service_role;
comment on view public.account_cleanup_attention is
  'production-36h S1 M3, the owner''s list of deleted accounts whose cleanup is not done: select * from public.account_cleanup_attention order by since; One row per account_cleanups row not finished whose customer step has been open for 1 hour since step_opened_at (A10-06), whether or not a try ran: code cleanup_customer_open, finish stripe. S8 (private_data): and one row per row whose files step (the profile photo folder) is still open 1 hour after the deletion: code cleanup_files_open, finish developer, since created_at. The payment list''s shape: reason, one plain sentence; detail, the Stripe customer id or the photo folder and the last error (a status and a code) or none recorded yet; attempts. service_role only. payment_attention is unchanged.';

-- 3. R4a: a push registration counts only from a session that is still signed in.
create or replace function public.register_push_token(p_token text, p_platform text default 'unknown'::text)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_user uuid := auth.uid();
  v_session uuid;
begin
  perform public.require_active_caller();
  v_session := nullif(auth.jwt() ->> 'session_id', '')::uuid;
  if v_user is null
     or (v_session is not null and not exists (select 1 from auth.sessions s where s.id = v_session)) then
    raise exception 'Not signed in';
  end if;
  if p_token is null or btrim(p_token) = '' then
    raise exception 'Empty push token';
  end if;

  insert into public.push_tokens (user_id, token, platform, active, last_seen_at)
  values (v_user, btrim(p_token), coalesce(p_platform, 'unknown'), true, now())
  on conflict (token) do update
    set user_id      = excluded.user_id,
        platform     = excluded.platform,
        active       = true,
        last_seen_at = now();
end;
$function$;
revoke all on function public.register_push_token(text,text) from public, anon, authenticated, service_role;
grant execute on function public.register_push_token(text,text) to authenticated;
comment on function public.register_push_token(text,text) is
  'Binds this phone''s push token to the caller (a phone that changes hands moves to the newest account). S8 R4a (private_data): refused with "Not signed in" when the caller''s token names a session that has ended, so a late registration from a signed-out session cannot take the phone back.';

-- 4. R3: one rule for whose facts a caller may read, and the raw rating totals retired.
create function public.profile_readable(p_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $function$
  select p_id = auth.uid()
      or public.is_profile_active(p_id)
      or public.profile_visible(p_id);
$function$;
revoke all on function public.profile_readable(uuid) from public, anon, authenticated, service_role;
comment on function public.profile_readable(uuid) is
  'S8 R3 (private_data): whose reviews and statistics a definer function may hand the caller: the caller herself, an active account, or the other party of a job with a hire (profile_visible). A suspended or deleted account is shown only to its past job partners; to anyone else it reads as an unknown id. Unlike the profiles_hide_suspended row rule, a deleted account''s tombstone gives no right: the tombstone row says only "Deleted user". No client right: only those functions call it.';

create or replace function public.recompute_profile_rating()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  target uuid := coalesce(new.reviewee_id, old.reviewee_id);
begin
  -- S8 R3: the raw totals counted every review, a hidden or blind-period one included, and any
  -- signed-in reader could read them. Nothing reads them (every rating shown is a revealed summary,
  -- lib/reviews.ts); they now stay 0 for every account whose reviews change.
  update public.profiles p
  set rating_count = 0,
      rating_avg = 0
  where p.id = target;
  return null;
end;
$function$;

-- public.client_job_stats(uuid)
CREATE OR REPLACE FUNCTION public.client_job_stats(p_client_id uuid)
 RETURNS TABLE(posted bigint, completed bigint, cancelled bigint, cancelled_after_hire bigint, rehires bigint, would_again_yes bigint, would_again_total bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
select public.require_active_caller();
  select
    count(*) filter (where status <> 'draft'),
    count(*) filter (where status = 'completed'),
    count(*) filter (where status = 'cancelled'),
    count(*) filter (where status = 'cancelled' and assigned_worker_id is not null),
    -- D5: rehires — among this client's non-draft jobs that ever had a worker
    -- assigned, every job beyond a worker's first is a repeat hire.
    count(*) filter (where status <> 'draft' and assigned_worker_id is not null)
      - count(distinct assigned_worker_id) filter (where status <> 'draft' and assigned_worker_id is not null),
    (select count(*)
       from public.reviews r
       join public.jobs j on j.id = r.job_id
      where j.client_id = p_client_id
        and r.reviewee_id = p_client_id
        and r.would_again = true
        and public.review_is_revealed(r.job_id, r.reviewer_id, r.reviewee_id, r.created_at)
        and public.profile_readable(p_client_id)),
    (select count(*)
       from public.reviews r
       join public.jobs j on j.id = r.job_id
      where j.client_id = p_client_id
        and r.reviewee_id = p_client_id
        and r.would_again is not null
        and public.review_is_revealed(r.job_id, r.reviewer_id, r.reviewee_id, r.created_at)
        and public.profile_readable(p_client_id))
  from public.jobs
  where client_id = p_client_id
    and public.profile_readable(p_client_id);
$function$;

revoke all on function public.client_job_stats(uuid) from public, anon, authenticated, service_role;
grant execute on function public.client_job_stats(uuid) to authenticated;

comment on function public.client_job_stats(uuid) is
  'Counted (never estimated) posting history for any client — the JobDetail trust signal, and since R8a (D5) the worker''s look at a customer''s record before bidding: cancellations after a hire, repeat hires, and would-work-for-them-again over REVEALED customer-role reviews only. SECURITY DEFINER because the counts deliberately cover rows the viewer cannot read row-wise. S8 R3 (private_data): a client the caller may not see (profile_readable) is counted as an unknown id: all zeros.';

-- public.worker_job_stats(uuid)
CREATE OR REPLACE FUNCTION public.worker_job_stats(p_worker uuid)
 RETURNS TABLE(category text, job_count integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
select public.require_active_caller();
  select j.category::text, count(*)::int
  from public.jobs j
  where j.assigned_worker_id = p_worker
    and j.status = 'completed'
    and public.profile_readable(p_worker)
  group by j.category
  order by count(*) desc, j.category::text asc;
$function$;

revoke all on function public.worker_job_stats(uuid) from public, anon, authenticated, service_role;
grant execute on function public.worker_job_stats(uuid) to authenticated;

comment on function public.worker_job_stats(uuid) is
  'Completed job counts per category for one worker. Aggregate only — exposes no job rows. S8 R3 (private_data): no rows for a worker the caller may not see (profile_readable), as for an unknown id.';

-- public.profile_review_summaries(uuid[],text)
CREATE OR REPLACE FUNCTION public.profile_review_summaries(p_users uuid[], p_role text DEFAULT 'worker'::text)
 RETURNS TABLE(user_id uuid, total integer, average numeric, five integer, four integer, three integer, two integer, one integer, shown_average numeric, is_new boolean, completed_jobs integer, on_time_pct numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_m numeric;
begin
  perform public.require_active_caller();
  if p_role not in ('worker', 'customer') then
    raise exception 'Role must be worker or customer';
  end if;
  -- D4: the platform prior m — the average rating over ALL revealed reviews
  -- of this role, anyone's; 4.5 when the platform has none yet. Computed once
  -- per call: profile_review_summary's query, verbatim.
  select avg(r.rating)::numeric into v_m
  from public.reviews r
  join public.jobs j on j.id = r.job_id
  where public.review_is_revealed(r.job_id, r.reviewer_id, r.reviewee_id, r.created_at)
    and case p_role
          when 'worker' then j.assigned_worker_id = r.reviewee_id
          else j.client_id = r.reviewee_id
        end;
  v_m := coalesce(v_m, 4.5);

  return query
  select
    u.id,
    -- count(rv.rating), not count(*): a LEFT JOIN row with no review counts 0.
    count(rv.rating)::integer,
    round(avg(rv.rating)::numeric, 2),
    count(rv.rating) filter (where rv.rating = 5)::integer,
    count(rv.rating) filter (where rv.rating = 4)::integer,
    count(rv.rating) filter (where rv.rating = 3)::integer,
    count(rv.rating) filter (where rv.rating = 2)::integer,
    count(rv.rating) filter (where rv.rating = 1)::integer,
    -- D4: shrinkage toward the prior with weight 5 — (5m + sum) / (5 + n).
    (5 * v_m + coalesce(sum(rv.rating), 0)) / (5 + count(rv.rating)),
    count(rv.rating) < 3,
    -- completed_jobs: worker_job_stats' predicate (worker role) and
    -- client_job_stats' completed predicate (customer role), verbatim, so the
    -- three never disagree.
    (select count(*)::integer
       from public.jobs j
      where case p_role
              when 'worker' then j.assigned_worker_id = u.id
              else j.client_id = u.id
            end
        and j.status = 'completed'
        and public.profile_readable(u.id)),
    -- on_time_pct: the profile column as it stands; null is unknown.
    (select p.on_time_pct from public.profiles p where p.id = u.id and public.profile_readable(u.id))
  from (select distinct x as id from unnest(p_users) as x) u
  -- The single's WHERE (r8a lines 277-285) with r.reviewee_id = u.id and the
  -- same auth.uid() guard, as a lateral so each id joins only its own rows.
  left join lateral (
    select r.rating
    from public.reviews r
    join public.jobs j on j.id = r.job_id
    where r.reviewee_id = u.id
      and auth.uid() is not null
      and public.profile_readable(u.id)
      and public.review_is_revealed(r.job_id, r.reviewer_id, r.reviewee_id, r.created_at)
      and case p_role
            when 'worker' then j.assigned_worker_id = r.reviewee_id
            else j.client_id = r.reviewee_id
          end
  ) rv on true
  group by u.id
  order by u.id;
end;
$function$;

revoke all on function public.profile_review_summaries(uuid[],text) from public, anon, authenticated, service_role;
grant execute on function public.profile_review_summaries(uuid[],text) to authenticated;

comment on function public.profile_review_summaries(uuid[],text) is
  'n6: the batch form of profile_review_summary for list surfaces (compare bids, worker search, saved workers, search scoring) — one row per distinct id in p_users, ordered by user_id. Same visibility (any signed-in user; refused to anon), same reveal rule (review_is_revealed: counterpart written or 7 days old), same shrinkage — shown_average = (5m + sum)/(5 + n) with m the platform-wide revealed average for the role, 4.5 when the platform has none — and the same is_new under three revealed reviews. completed_jobs (worker_job_stats'' predicate for the worker role, client_job_stats'' completed predicate for the customer role) and on_time_pct (profiles.on_time_pct; null when unknown, never zero) ride along so the client makes one call per list. S8 R3 (private_data): for a person the caller may not see (profile_readable) those two read as for an unknown id: 0 and null.';

-- public.profile_review_summary(uuid,text)
CREATE OR REPLACE FUNCTION public.profile_review_summary(p_user uuid, p_role text DEFAULT 'worker'::text)
 RETURNS TABLE(total integer, average numeric, five integer, four integer, three integer, two integer, one integer, shown_average numeric, is_new boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_m numeric;
begin
  perform public.require_active_caller();
  if p_role not in ('worker', 'customer') then
    raise exception 'Role must be worker or customer';
  end if;
  -- D4: the platform prior m — the average rating over ALL revealed reviews
  -- of this role, anyone's; 4.5 when the platform has none yet.
  select avg(r.rating)::numeric into v_m
  from public.reviews r
  join public.jobs j on j.id = r.job_id
  where public.review_is_revealed(r.job_id, r.reviewer_id, r.reviewee_id, r.created_at)
    and case p_role
          when 'worker' then j.assigned_worker_id = r.reviewee_id
          else j.client_id = r.reviewee_id
        end;
  v_m := coalesce(v_m, 4.5);

  return query
  select
    count(*)::integer,
    round(avg(r.rating)::numeric, 2),
    count(*) filter (where r.rating = 5)::integer,
    count(*) filter (where r.rating = 4)::integer,
    count(*) filter (where r.rating = 3)::integer,
    count(*) filter (where r.rating = 2)::integer,
    count(*) filter (where r.rating = 1)::integer,
    -- D4: shrinkage toward the prior with weight 5 — (5m + sum) / (5 + n).
    (5 * v_m + coalesce(sum(r.rating), 0)) / (5 + count(*)),
    count(*) < 3
  from public.reviews r
  join public.jobs j on j.id = r.job_id
  where r.reviewee_id = p_user
    and auth.uid() is not null
    and public.profile_readable(p_user)
    and public.review_is_revealed(r.job_id, r.reviewer_id, r.reviewee_id, r.created_at)
    and case p_role
          when 'worker' then j.assigned_worker_id = r.reviewee_id
          else j.client_id = r.reviewee_id
        end;
end;
$function$;

revoke all on function public.profile_review_summary(uuid,text) from public, anon, authenticated, service_role;
grant execute on function public.profile_review_summary(uuid,text) to authenticated;

comment on function public.profile_review_summary(uuid,text) is
  'D4 (R8a): the rating header over REVEALED reviews of one role. shown_average = (5m + sum)/(5 + n) with m the platform-wide revealed average for that role (4.5 when the platform has none); is_new under three revealed reviews. average stays the raw per-user mean the distribution below it explains. S8 (private_data): a person the caller may not see (profile_readable: a suspended or deleted account, but for its past job partners) reads as an unknown id: no reviews.';

-- public.profile_reviews(uuid,integer,integer,text)
CREATE OR REPLACE FUNCTION public.profile_reviews(p_user uuid, p_limit integer DEFAULT 20, p_offset integer DEFAULT 0, p_role text DEFAULT 'worker'::text)
 RETURNS TABLE(id uuid, rating integer, comment text, photos jsonb, created_at timestamp with time zone, reviewer_id uuid, reviewer_name text, reviewer_avatar_url text, job_category text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  perform public.require_active_caller();
  if p_role not in ('worker', 'customer') then
    raise exception 'Role must be worker or customer';
  end if;
  return query
  select
    r.id,
    r.rating,
    r.comment,
    r.photos,
    r.created_at,
    r.reviewer_id,
    p.full_name,
    p.avatar_url,
    j.category::text
  from public.reviews r
  join public.profiles p on p.id = r.reviewer_id
  join public.jobs j on j.id = r.job_id
  where r.reviewee_id = p_user
    and auth.uid() is not null
    and public.profile_readable(p_user)
    and public.review_is_revealed(r.job_id, r.reviewer_id, r.reviewee_id, r.created_at)
    and case p_role
          when 'worker' then j.assigned_worker_id = r.reviewee_id
          else j.client_id = r.reviewee_id
        end
  order by r.created_at desc
  limit least(greatest(coalesce(p_limit, 20), 1), 50)
  offset greatest(coalesce(p_offset, 0), 0);
end;
$function$;

revoke all on function public.profile_reviews(uuid,integer,integer,text) from public, anon, authenticated, service_role;
grant execute on function public.profile_reviews(uuid,integer,integer,text) to authenticated;

comment on function public.profile_reviews(uuid,integer,integer,text) is
  'D3 (R8a): one page of REVEALED reviews about p_user in the requested role — worker reviews are those where the job''s assigned worker was the reviewee, customer reviews those where the job''s client was. The join to jobs is the role derivation; there is no role column. S8 (private_data): none about a person the caller may not see (profile_readable: a suspended or deleted account, but for its past job partners), as for an unknown id.';

-- 5. R4b: which claimed phones are still the recipient's, asked right before a push leaves.
create function public.push_targets_current(p_pairs jsonb)
returns table (recipient_id uuid, token text)
language sql
stable
security definer
set search_path = public, pg_temp
as $fn$
  select t.user_id, t.token
  from jsonb_to_recordset(coalesce(p_pairs, '[]'::jsonb)) as p(recipient_id uuid, token text)
  join public.push_tokens t on t.token = p.token and t.user_id = p.recipient_id and t.active;
$fn$;
revoke all on function public.push_targets_current(jsonb) from public, anon, authenticated;
grant execute on function public.push_targets_current(jsonb) to service_role;
comment on function public.push_targets_current(jsonb) is
  'S8 R4b (private_data), service_role only (send-push): of the given (recipient_id, token) pairs, the ones whose push_tokens row still binds that token to that recipient and is on. Asked right before each Expo request, so a phone that changed hands or an account deleted since the claim gets nothing.';

-- 6. R5: create_review, the party check first.
-- public.create_review(uuid,uuid,integer,text,jsonb,boolean)
CREATE OR REPLACE FUNCTION public.create_review(p_job_id uuid, p_reviewee_id uuid, p_rating integer, p_comment text DEFAULT NULL::text, p_photos jsonb DEFAULT '[]'::jsonb, p_would_again boolean DEFAULT NULL::boolean)
 RETURNS public.reviews
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_user uuid := auth.uid();
  v_job public.jobs;
  v_review public.reviews;
  v_photos jsonb := coalesce(p_photos, '[]'::jsonb);
begin
  perform public.require_active_caller();
  select * into v_job from public.jobs where id = p_job_id;
  -- S8 R5: the party check first, so an outsider learns nothing of the job's state.
  if not found or v_user is null
     or (v_user is distinct from v_job.client_id and v_user is distinct from v_job.assigned_worker_id)
     or v_job.status <> 'completed' then
    raise exception 'Completed job not found';
  end if;
  -- D2 (R8a): 30 days from completion to write. NULL completed_at (legacy
  -- rows) enforces no window. A separate clock from the D1 blind window.
  if v_job.completed_at is not null and now() > v_job.completed_at + interval '30 days' then
    raise exception 'Review window has closed';
  end if;
  if v_user is null or not public.is_active_user() then
    raise exception 'Active authentication required';
  end if;
  if not (
    (v_job.client_id = v_user and p_reviewee_id = v_job.assigned_worker_id)
    or (v_job.assigned_worker_id = v_user and p_reviewee_id = v_job.client_id)
  ) then
    raise exception 'Review parties are invalid';
  end if;
  if p_rating not between 1 and 5 then
    raise exception 'Rating must be between 1 and 5';
  end if;
  if length(coalesce(p_comment, '')) > 1000 then
    raise exception 'Review comment is too long';
  end if;
  if jsonb_typeof(v_photos) <> 'array' or jsonb_array_length(v_photos) > 5 then
    raise exception 'Reviews can carry at most 5 photos';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(v_photos) as photo(value)
    where jsonb_typeof(photo.value) <> 'string'
       or length(photo.value #>> '{}') > 2048
  ) then
    raise exception 'Each review photo must be a valid URL or storage reference';
  end if;

  insert into public.reviews (
    job_id, reviewer_id, reviewee_id, rating, comment, photos, would_again
  )
  values (
    p_job_id, v_user, p_reviewee_id, p_rating, nullif(btrim(p_comment), ''), v_photos, p_would_again
  )
  returning * into v_review;

  return v_review;
end;
$function$;

revoke all on function public.create_review(uuid,uuid,integer,text,jsonb,boolean) from public, anon, authenticated, service_role;
grant execute on function public.create_review(uuid,uuid,integer,text,jsonb,boolean) to authenticated;

-- (no comment on public.create_review(uuid,uuid,integer,text,jsonb,boolean))

commit;
