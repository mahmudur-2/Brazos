-- admin_decision_exact — night run 2026-11-28, S5 (Codex audit P2-01, P2-02, P2-03, P2-08, P2-09, P3-03).
-- Proof: supabase/tests/509_admin_decision_exact.sql; tests/adminAttention.test.mjs.
--
-- WHAT WAS WRONG. An admin's button could act on another thing than the card he read.
--   P2-03: the app sent only the job and the side, and the decision took whichever report was open
--          when the call arrived: a report the customer filed after the admin read the card was closed.
--   P2-01: a tip's line (transfer_issue_open, the tip's amount) offered Refund Customer and Pay Worker,
--          which act on the JOB payment.
--   P2-09: Pay Worker was offered and recorded on a payment the payout queue never sends (refunded in
--          full, or a part refund that leaves less than the payout), and a job with no payment row
--          offered both money buttons, which moved nothing.
--   P2-08: after a decision the customer could file a new report and freeze the awarded payout again,
--          though Terms section 4 says the decision settles the held payment.
--   P2-02: an admin who was a party to a hired or started job could suspend the other party, and the
--          suspension refunded the job in full to the customer, the admin included.
--   P3-03: a report could pair a real message, review or job by one person with another person.
--
-- WHAT CHANGES.
-- 0. Written from the live definitions (function_fingerprint(), on the database after
--    20261128020000_stripe_truth_first): admin_issue_options 9cb81252e7d2cf0e67753d753a7cb696,
--    admin_attention e2f74c9383eb46e3376431320eed1a17, admin_decide_issue 7f5fa48481d00a380426ed2ef381a97d,
--    ban_user 770725f8d7acb99d6155cb156b5268ec (all pinned in 475_active_account_catalog.sql), and
--    open_job_dispute as 20261116400500_active_account_rule.sql states it. No DO block checks them here
--    (the migration scan stops a file that runs code at once); the pins are in 475, changed there on
--    purpose. A later file that restates any of them re-derives from this one.
-- 1. admin_decisions gains report_id (the report that was decided) and closed_only (true when the admin
--    closed a report with nothing left to move: no money moved, and side then holds 'customer' only
--    because the column may not be empty; it says nothing). Added columns only.
-- 2. admin_issue_options(job, admin), restated from 20261116420000_admin_attention.sql:
--    - no payment row, or a payment refunded in full, with an open report: the only decision is
--      'close', note 'Nothing is left to pay or refund, so the report can only be closed.';
--    - a worker side only when the payout queue would send it (transfers_due: held or partly
--      refunded, and the payout no more than the charge less the refunds that landed); otherwise
--      note 'Part of this payment was already refunded, so the worker cannot be paid in the app.'
-- 3. admin_attention(), restated from the same file: decisions only on issue_open, issue_no_show and
--    job_closed_money_held; transfer_issue_open (a job's or a tip's payout waiting on a report) has
--    none, and the note 'Decide this on the card of the issue report.' (that report has its own line).
-- 4. NEW admin_decide_line(job, key, side): admin_decide_issue's body, with the card's key. Under the
--    locks (job, payment, open report, resolve's order), the line with that key must still be on the
--    list, for that job, with a deciding code and the locked job payment; otherwise 'This card changed
--    since you read it. Read it again before you decide.' The key is code:payment:md5(ref) and ref is
--    the report's id on a report line and the payment's id on job_closed_money_held, so a replaced
--    report or another payment is another key. 'close' closes the report only (status resolved, note
--    'Closed in the app by a Brazos admin. No money moved.'); no payment row is touched.
-- 5. admin_decide_issue(job, side), same signature: refuses with 'Update the app to decide this.' An
--    installed build that sends no key decides nothing. No DROP.
-- 6. ban_user(target, report), restated from 20261116400500_active_account_rule.sql: after the
--    account lock and the job locks, a target the caller has a hired or started job with is refused:
--    'You have an unfinished job with this person, so you cannot suspend them. Cancel your job with
--    them first.' Nothing is cancelled and no money moves; Terms section 12's refund is not reached.
-- 7. open_job_dispute(job, reason, details), restated from the same file: a job with a resolved report
--    is refused: 'Brazos already decided an issue on this job, so it cannot be reported again.' A
--    withdrawn report is no decision.
-- 8. NEW trigger reports_subject_author (report_subject_author(), no client may call it): a report with
--    a subject names that subject's author (a message's sender, a review's writer, a job's customer,
--    the profile's own person; a portfolio_item has no table since lean_v1, so no author); otherwise
--    'This could not be reported. Reload and try again.' It reads as the definer, so a review the reporter reads through a profile (not
--    the table) is found. A report about a person alone is unchanged. S6b (Gemini review): a report that
--    names a job and a message, review or job names that subject's own job, else the same sentence.
--
-- Additive under scripts/staging-scan.sh.

begin;

-- ---------------------------------------------------------------------------
-- 1. admin_decisions: the report decided, and the close.
-- ---------------------------------------------------------------------------
alter table public.admin_decisions add column report_id uuid references public.job_disputes(id);
alter table public.admin_decisions add column closed_only boolean not null default false;
comment on column public.admin_decisions.report_id is
  'S5: the issue report the admin decided (the one on the card he read); null when the card had none (job_closed_money_held).';
comment on column public.admin_decisions.closed_only is
  'S5: true when the admin closed a report with nothing left to pay or refund (admin_decide_line ''close''): no money moved, and side then holds ''customer'' only because it may not be empty; it says nothing. Every reader of side reads this first.';

-- ---------------------------------------------------------------------------
-- 2. admin_issue_options(job, admin).
-- ---------------------------------------------------------------------------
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
  if v_dispute.id is null and not v_park and not (v_job.status = 'cancelled' and v_undirected) then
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

  sides := case when v_customer then array['customer'] else '{}'::text[] end
           || case when v_worker then array['worker'] else '{}'::text[] end;
  note := case
            when v_card then 'The worker cannot be paid while the customer''s bank reviews a card dispute on this payment.'
            when v_refund then 'A refund to the customer was sent or may have been sent, so a decision cannot change it now. Ask your developer.'
            when v_short then 'Part of this payment was already refunded, so the worker cannot be paid in the app.'
            when v_cancelled then 'The app cannot pay the worker of a cancelled job. If the worker must be paid, ask your developer.'
            when v_gone then 'The worker''s account was deleted, so the worker cannot be paid in the app.'
          end;
end;
$function$;
revoke all on function public.admin_issue_options(uuid, uuid) from public, anon, authenticated, service_role;
comment on function public.admin_issue_options(uuid, uuid) is
  'O1: the decision open on a job for one admin. own: the admin is the job''s customer or hired worker (nothing offered). sides: the sides resolve_job_dispute accepts now, customer first, from its own branches read without a lock (a transfer whose result is not recorded, no issue and no park and no cancelled undirected payment, an unfinished job: none; a card dispute: no worker, also on a no-show claim; a refund it may not change: not that side; a cancelled job outside the no-show and fee-park branches: the customer only; a payee whose account is deleted: no worker, in every branch). S5 (P2-09): no payment row or a payment refunded in full, with an open report: only ''close''; a worker side only when the payout queue would send it (held or partly refunded, the payout within the charge less the refunds that landed). note: null, or one plain sentence why a side is not offered. Owner only.';

-- ---------------------------------------------------------------------------
-- 3. admin_attention(): decisions only on a report line or a cancelled held payment.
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
       where l.code in ('issue_open', 'issue_no_show', 'job_closed_money_held')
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
  'O1: the owner''s list for an active admin in the app (require_active_caller first, then ''Only admins may see this list''). One row per line (admin_attention_lines), ordered by since then key. decisions: the sides admin_decide_line accepts now (admin_issue_options: customer, worker, or close), on issue_open, issue_no_show and job_closed_money_held lines only (S5, P2-01: not on transfer_issue_open, whose report has its own line; its note says so), never on the admin''s own job; job_title on every line with a job; names (''Deleted user'' for a deleted account), the open issue''s reason, details and time, the sign-in phone and email from auth.users (none for a deleted account) and the job''s arrived, work started (job_work_starts), completed and cancelled times only when decisions is not empty; decision_note: null or one sentence why a side is not offered. Contacts go into no notice, seen row or log.';

-- ---------------------------------------------------------------------------
-- 4. admin_decide_line(job, key, side): the decision on the card the admin read.
-- ---------------------------------------------------------------------------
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
                    and l.code in ('issue_open', 'issue_no_show', 'job_closed_money_held')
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
  'S5: an active admin decides the card he read (require_active_caller first; ''Only admins may decide issues''; ''Resolve in favour of the worker or the customer'' for a side other than customer, worker or close; the job, payment and open issue locks in resolve''s own order; ''Job not found''). Under the locks the line with p_key must still be on the list for this job, on issue_open, issue_no_show or job_closed_money_held, naming the locked job payment; otherwise ''This card changed since you read it. Read it again before you decide.'' Then the admin''s own job is refused, and a side the options do not offer now: ''This decision is not open for this job now. Reload the list.''. customer or worker: resolve_job_dispute(job, side, ''Decided in the app by a Brazos admin.''), whose errors pass through unchanged; close: only the open report is resolved, note ''Closed in the app by a Brazos admin. No money moved.'', no payment row touched. One admin_decisions row (report_id; closed_only true on a close). Returns nothing; sends no notice.';

-- ---------------------------------------------------------------------------
-- 5. admin_decide_issue(job, side): an installed build that sends no key decides nothing.
-- ---------------------------------------------------------------------------
create or replace function public.admin_decide_issue(p_job_id uuid, p_in_favour_of text)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
begin
  perform public.require_active_caller();
  raise exception 'Update the app to decide this.';
end;
$function$;
revoke all on function public.admin_decide_issue(uuid, text) from public, anon, authenticated, service_role;
grant execute on function public.admin_decide_issue(uuid, text) to authenticated;
comment on function public.admin_decide_issue(uuid, text) is
  'S5 (P2-03): the decision of the builds before admin_decide_line, which send the job and the side but not the card. It decides nothing: require_active_caller first, then ''Update the app to decide this.'' Kept (same signature, no DROP) so such a build reads a plain sentence.';

-- ---------------------------------------------------------------------------
-- 6. ban_user(): never a person the caller has a hired or started job with.
-- ---------------------------------------------------------------------------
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
  'Admin only (an ACTIVE admin, current_user_is_admin(); A3); never an admin account, the caller''s own included (S4-10). ban_switch (S4-01): takes the account lock (lock_account, exclusive; A8-02), locks the account''s jobs, then (S5, P2-02) refuses a target the caller has a hired or started job with (''You have an unfinished job with this person, so you cannot suspend them. Cancel your job with them first.''; nothing changes), then (A8-01, Terms section 12) cancels every unfinished one through cancel_job_core() in its account_suspended mode, the account as actor: its open, hired or started jobs as customer and its hired or started jobs as worker are always cancelled, cancelled_at stamped, cancelled_by and cancel_reason null; a checkout never finished is voided as cancel_job() voids it, an undirected held payment is refunded in full (refund_reason account_suspended) except on its started job as customer, where the held row is left undirected for the operator (A11 review 2), and a payment that already has a direction keeps it (a ban never claws money back); the other party gets one jobs notice. Then its other pending offers are settled (settle_offers_of_suspended), then the account is banned (the profiles_ban_record_sign_in_phone trigger records the sign-in phone; B1), the thread on each cancelled job that has another party gets its line, its push tokens are switched off, and the report is actioned. No sign-in ban: auth.users is not touched.';

-- ---------------------------------------------------------------------------
-- 7. open_job_dispute(): a decided job is not reported again.
-- ---------------------------------------------------------------------------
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

  -- S5 (P2-08): Terms section 4: Brazos's decision settles the held payment. A job whose issue was
  -- decided is not reported again (a withdrawn report is no decision).
  if exists (select 1 from public.job_disputes where job_id = p_job_id and status = 'resolved') then
    raise exception 'Brazos already decided an issue on this job, so it cannot be reported again.';
  end if;

  -- The freeze only means something while the money is still holdable.
  select * into v_payment
  from public.payments
  where job_id = p_job_id and kind = 'job_payment'
    and status not in ('failed', 'voided')
  for update;
  if found and v_payment.status in ('released', 'paid_out') then
    raise exception 'This payment was already released and can no longer be held';
  end if;
  if found and public.payment_transfer_unconfirmed(v_payment) then
    raise exception 'This payment is already on its way to the worker and can no longer be held';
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
  'The customer reports an issue on a completed job, freezing release (manual and auto) while it stays open. One open report per job; a second call returns the existing one. Refused once the payment has released, and (S5, P2-08: Terms section 4, the decision settles the held payment) once Brazos decided an issue on the job: ''Brazos already decided an issue on this job, so it cannot be reported again.'' A withdrawn report is no decision.';

-- ---------------------------------------------------------------------------
-- 8. A report names the author of what it quotes.
-- ---------------------------------------------------------------------------
create or replace function public.report_subject_author()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_author uuid;
begin
  if new.subject_kind is null or new.subject_id is null then
    return new;   -- reports_subject_valid decides the shape
  end if;
  v_author := case new.subject_kind
                when 'profile' then new.subject_id
                when 'message' then (select m.sender_id from public.messages m where m.id = new.subject_id)
                when 'review' then (select r.reviewer_id from public.reviews r where r.id = new.subject_id)
                when 'job' then (select j.client_id from public.jobs j where j.id = new.subject_id)
                when 'portfolio_item' then null   -- no table since lean_v1: no author
                else new.reported_id              -- a kind reports_subject_valid refuses
              end;
  if v_author is distinct from new.reported_id then
    raise exception 'This could not be reported. Reload and try again.';
  end if;
  -- S6b (Gemini review): a report that names a job names the job of what it quotes (a message of a
  -- direct thread has none, so it names none).
  if new.job_id is not null and new.subject_kind in ('message', 'review', 'job')
     and new.job_id is distinct from (case new.subject_kind
                                        when 'message' then (select m.job_id from public.messages m where m.id = new.subject_id)
                                        when 'review' then (select r.job_id from public.reviews r where r.id = new.subject_id)
                                        when 'job' then new.subject_id
                                      end) then
    raise exception 'This could not be reported. Reload and try again.';
  end if;
  return new;
end;
$function$;
revoke all on function public.report_subject_author() from public, anon, authenticated, service_role;
comment on function public.report_subject_author() is
  'S5 (P3-03): BEFORE INSERT OR UPDATE OF reported_id, subject_kind, subject_id on reports. A report with a subject must name its author: a message''s sender, a review''s writer, a job''s customer, or the profile''s own person (a portfolio_item has no table since lean_v1, so it has no author); otherwise ''This could not be reported. Reload and try again.'' A subject without its id or of an unknown kind is left to reports_subject_valid. Reads as the definer, so a subject the reporter sees only through a reader function (a review) is found. A report about a person alone (no subject) is unchanged. S6b: a report with a job and a message, review or job subject names that subject''s own job (the message''s, the review''s, the job itself), else the same sentence. No client may call it.';

create trigger reports_subject_author
  before insert or update of reported_id, subject_kind, subject_id on public.reports
  for each row execute function public.report_subject_author();

commit;
