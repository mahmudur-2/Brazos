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
--     account_cleanup_guard are unchanged.
-- R4a. register_push_token (restated): the last write won, so a registration of the person who signed
--     out that landed after the next person's bound the shared phone back to her (her message previews
--     on his phone). Now a call whose token names a session (auth.jwt() ->> 'session_id', in every
--     token the sign-in service issues) that no longer exists in auth.sessions is refused with the
--     function's own "Not signed in". A call whose claims name no session is unchanged.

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
    order by c.next_attempt_at, c.id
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
  'production-36h S1 M3, service_role only (process-settlements): up to 10 account_cleanups rows that are due (next_attempt_at at most one minute from now, so a 5-minute timer never skips one) and not finished or whose files step is open (S8 R2), oldest first, for update skip locked, each leased for 10 minutes (next_attempt_at 10 minutes plus the early minute ahead, so no claim hands it out again before 10 minutes): the row id, the account, its Stripe customer id and whether each step is done.';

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
  update public.account_cleanups set files_done = true where id = p_id;
$fn$;
revoke all on function public.record_account_files(uuid) from public, anon, authenticated;
grant execute on function public.record_account_files(uuid) to service_role;
comment on function public.record_account_files(uuid) is
  'S8 R2 (private_data), service_role only (process-settlements, _shared/accountCleanup.ts): the files step of one account_cleanups row is done: the settlements timer emptied the deleted account''s avatars/<id>/ folder through the Storage API and listed it empty. record_account_cleanup, called after it in the same pass, clears the row''s last error.';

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

commit;
