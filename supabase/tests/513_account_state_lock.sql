-- 513_account_state_lock.sql — night 2026-11-28, S3 (20261128090000_account_state_lock.sql): an
-- account's state (active, suspended, deleted) is decided under ONE lock, the account lock
-- (lock_account, ban_switch 2c), and every action that depends on it reads the state after it holds
-- that lock.
--   §1 the guard takes the caller's account lock, shared, in every guarded function (a plpgsql writer,
--      a stable sql reader, the push and the profile writers); an exempt function takes none.
--   §2 the guard's own order: the mark, then the lock, then the reads; volatile, so its reads after a
--      wait see what committed meanwhile.
--   §3 the lock order of the whole catalog: an account lock before any row lock, exclusive only in the
--      ban, the deletion and the repair pass, and one account lock only in each of them.
--   §4 a deleted account is no longer active, also when it was suspended first.
--   §6 accepting again: a cancelled job says so (no "hired" answer); a hire that stands answers as before.
--   §7 a direct offer takes the worker's account lock as well, before it reads the worker.
--   §8 a ban voids the unpaid tips waiting for the suspended worker.
--   §9 the payout account is saved under the account lock, never for a suspended or deleted account.
--   §10 ban_user: a suspended customer's unpaid tip is voided too; an admin cannot suspend the other
--      party of his own job while its money is not settled; a suspension that names no account is refused.
--   §11 unban_user: under the account lock, exclusive; never an unban that would release a held payment
--      at once (its review window over).
--   §12 accept_offer refuses a caller who is not a party before it takes any lock.
--   §5 (last) a guarded reader still answers in a read-only transaction (the shared lock is no write).
--
-- One session proves the locks are TAKEN, in which ORDER, and that each read is made again after them
-- (the state changed between two calls). That a call which WAITED for a ban or a deletion then reads
-- what committed is proven with two sessions on the local stack, not in this suite.
--
-- THE CAST: Ada (admin); Lia, Pia, Ron, Uma (one guarded call each) and Eve (an exempt call only);
-- Bart (suspended, then deleted), Bea (suspended), Dee (deleted), Ola (active, for §5); Cia and Wyn
-- (a customer and a worker, §6); Cyd and Wren (§7);
-- Cole (a customer), Tess (a worker he tipped, then suspended) and Tad (another worker, §8);
-- Sam, Sib (suspended) and Sly (deleted), whose payout accounts the service role saves (§9); Cas and
-- Tim (a tip, §10a), Cal and Cob (customers of Ada's own done jobs, §10b-e); Uri, Una and Ula (unbans, §11);
-- Kit, Kip and Zed (a stranger to their offer, §12).
-- Everything rolls back.
\set tests_included 1
\ir _helpers.sql

begin;
set local search_path = public, extensions, pg_temp;
select plan(39);

-- The account lock rows this backend holds for one account: the modes, in order (471's reader).
create function pg_temp.account_locks(p_id uuid) returns text language sql as $$
  select string_agg(l.mode, ', ' order by l.mode)
  from pg_catalog.pg_locks l
  where l.locktype = 'advisory' and l.pid = pg_backend_pid() and l.granted
    and l.classid = 400500 and l.objsubid = 2 and l.objid = hashtext(p_id::text)::oid
$$;
create function pg_temp.err_of(p_sql text) returns text language plpgsql as $f$
declare
  v_state text;
  v_msg text;
  v_hint text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text, v_hint = pg_exception_hint;
  return v_state || ' | ' || v_msg || ' | ' || coalesce(v_hint, '');
end
$f$;
grant execute on function pg_temp.account_locks(uuid), pg_temp.err_of(text) to anon, authenticated, service_role;

select tests.create_user('s3.ada@brazos.test',  'Ada Admin')   as ada  \gset
select tests.create_user('s3.lia@brazos.test',  'Lia Lister')  as lia  \gset
select tests.create_user('s3.pia@brazos.test',  'Pia Profile') as pia  \gset
select tests.create_user('s3.ron@brazos.test',  'Ron Reader')  as ron  \gset
select tests.create_user('s3.uma@brazos.test',  'Uma Updater') as uma  \gset
select tests.create_user('s3.eve@brazos.test',  'Eve Exempt')  as eve  \gset
select tests.create_user('s3.bart@brazos.test', 'Bart Both')   as bart \gset
select tests.create_user('s3.bea@brazos.test',  'Bea Banned')  as bea  \gset
select tests.create_user('s3.dee@brazos.test',  'Dee Deleted') as dee  \gset
select tests.create_user('s3.ola@brazos.test',  'Ola Active')  as ola  \gset
select tests.create_user('s3.cia@brazos.test',  'Cia Client')  as cia  \gset
select tests.create_user('s3.wyn@brazos.test',  'Wyn Worker')  as wyn  \gset
select tests.create_user('s3.cyd@brazos.test',  'Cyd Client')  as cyd  \gset
select tests.create_user('s3.wren@brazos.test', 'Wren Worker') as wren \gset
select tests.create_user('s3.cole@brazos.test', 'Cole Client') as cole \gset
select tests.create_user('s3.tess@brazos.test', 'Tess Tipped') as tess \gset
select tests.create_user('s3.tad@brazos.test',  'Tad Active')  as tad  \gset
select tests.create_user('s3.sam@brazos.test',  'Sam Saver')   as sam  \gset
select tests.create_user('s3.sib@brazos.test',  'Sib Banned')  as sib  \gset
select tests.create_user('s3.sly@brazos.test',  'Sly Gone')    as sly  \gset
select tests.create_user('s3.cas@brazos.test',  'Cas Client')  as cas  \gset
select tests.create_user('s3.tim@brazos.test',  'Tim Worker')  as tim  \gset
select tests.create_user('s3.cal@brazos.test',  'Cal Client')  as cal  \gset
select tests.create_user('s3.cob@brazos.test',  'Cob Client')  as cob  \gset
select tests.create_user('s3.uri@brazos.test',  'Uri Unban')   as uri  \gset
select tests.create_user('s3.una@brazos.test',  'Una Client')  as una  \gset
select tests.create_user('s3.ula@brazos.test',  'Ula Client')  as ula  \gset
select tests.create_user('s3.kit@brazos.test',  'Kit Client')  as kit  \gset
select tests.create_user('s3.kip@brazos.test',  'Kip Worker')  as kip  \gset
select tests.create_user('s3.zed@brazos.test',  'Zed Nobody')  as zed  \gset
update public.profiles set is_admin = true where id = :'ada';

-- ---------------------------------------------------------------------------
-- 1. The guard takes the caller's account lock, shared.
-- ---------------------------------------------------------------------------
select is(
  row(pg_temp.account_locks(:'lia'), pg_temp.account_locks(:'pia'), pg_temp.account_locks(:'ron'),
      pg_temp.account_locks(:'uma'), pg_temp.account_locks(:'eve')),
  row(null::text, null::text, null::text, null::text, null::text),
  '1a: before any call, no account lock is held for the five'
);
select tests.authenticate_as(:'lia');
select (public.create_job(p_title := 'S3 lia open', p_description := 'probe row, rolled back', p_category := 'other',
  p_location := 'Probe Area', p_budget_min_cents := 4000, p_budget_max_cents := 6000)).id as jl \gset
select tests.authenticate_as(:'pia');
select public.register_push_token('ExponentPushToken[s3-pia]', 'ios');
select tests.authenticate_as(:'ron');
select count(*) from public.get_my_profile();
select tests.authenticate_as(:'uma');
select count(*) from public.update_my_profile('{"bio": "S3 probe"}'::jsonb);
select tests.authenticate_as(:'eve');
select public.current_user_is_banned();
select tests.clear_auth();
select is(
  row(pg_temp.account_locks(:'lia'), pg_temp.account_locks(:'pia'), pg_temp.account_locks(:'ron'),
      pg_temp.account_locks(:'uma'), pg_temp.account_locks(:'eve')),
  row('ShareLock'::text, 'ShareLock'::text, 'ShareLock'::text, 'ShareLock'::text, null::text),
  '1b: create_job, register_push_token, get_my_profile (a stable sql reader) and update_my_profile each hold the caller''s account lock, shared, until the transaction ends; current_user_is_banned (exempt) takes none'
);

-- ---------------------------------------------------------------------------
-- 2. The guard's own order, and a fresh read after the wait.
-- ---------------------------------------------------------------------------
select ok(
  (select p.provolatile = 'v'
      and position('if current_setting(''brazos.inactive_ok'', true) = v_uid::text then' in p.prosrc) > 0
      and position('perform public.lock_account(v_uid, true);' in p.prosrc)
          > position('if current_setting(''brazos.inactive_ok'', true) = v_uid::text then' in p.prosrc)
      and position('into v_active, v_suspended;' in p.prosrc)
          > position('perform public.lock_account(v_uid, true);' in p.prosrc)
      and position('from public.profiles p' in p.prosrc) > position('perform public.lock_account(v_uid, true);' in p.prosrc)
      -- one statement reads the account (one snapshot): one profiles read, no second predicate call
      and (length(p.prosrc) - length(replace(p.prosrc, 'from public.profiles', ''))) / length('from public.profiles') = 1
      and (length(p.prosrc) - length(replace(p.prosrc, 'is_profile_active(', ''))) / length('is_profile_active(') = 1
      and position('into v_active, v_suspended;' in p.prosrc) > position('from public.profiles p' in p.prosrc)
     from pg_catalog.pg_proc p where p.oid = 'public.require_active_caller()'::regprocedure),
  '2a: the guard is volatile and reads the account only after the mark and the account lock, in one statement (one snapshot)'
);

-- ---------------------------------------------------------------------------
-- 3. The lock order of the catalog, read case-blind and without -- comments. For every function that
--    names an account lock (lock_account, or the guard, which takes one): its LAST account lock comes
--    before its first row lock or row write; an exclusive lock is its last account lock; and every
--    account lock names its mode. Red controls, one per shape the rule must refuse.
-- ---------------------------------------------------------------------------
create function pg_temp.last_pos(p_body text, p_token text) returns integer language sql immutable as $$
  select case when position(p_token in p_body) = 0 then 0
              else length(p_body) - position(reverse(p_token) in reverse(p_body)) - length(p_token) + 2 end
$$;
create schema s3_red;
create function s3_red.row_first() returns void language plpgsql as $f$
begin
  perform 1 from public.jobs for update;
  perform public.lock_account(gen_random_uuid(), true);
end
$f$;
create function s3_red.exclusive() returns void language plpgsql as $f$
begin
  perform public.lock_account(gen_random_uuid(), false);
end
$f$;
create function s3_red.second_after_row() returns void language plpgsql as $f$
begin
  perform public.lock_account(gen_random_uuid(), true);
  perform 1 from public.jobs for update;
  perform public.lock_account(gen_random_uuid(), true);
end
$f$;
create function s3_red.write_first() returns void language plpgsql as $f$
begin
  update public.jobs set title = title where false;
  perform public.lock_account(gen_random_uuid(), true);
end
$f$;
create function s3_red.upper_case() returns void language plpgsql as $f$
BEGIN
  PERFORM 1 FROM public.jobs FOR UPDATE;
  PERFORM PUBLIC.LOCK_ACCOUNT(gen_random_uuid(), TRUE);
END
$f$;
create function s3_red.comment_hides() returns void language plpgsql as $f$
begin
  -- perform public.lock_account(x, true);
  perform 1 from public.jobs for update;
  perform public.lock_account(gen_random_uuid(), true);
end
$f$;
create function s3_red.after_exclusive() returns void language plpgsql as $f$
begin
  perform public.lock_account(gen_random_uuid(), false);
  perform public.lock_account(gen_random_uuid(), true);
end
$f$;
create function s3_red.mode_unknown(p boolean) returns void language plpgsql as $f$
begin
  perform public.lock_account(gen_random_uuid(), p);
end
$f$;
select is(
  (select string_agg(x.fn || ': ' || x.problem, '; ' order by x.fn)
     from (
       select p.oid::regprocedure::text as fn,
              concat_ws(', ',
                case when s.row_at > 0 and s.row_at < s.last_lock then 'a row lock or write before an account lock' end,
                case when s.excl_at > 0 then 'exclusive' end,
                case when s.excl_at > 0 and s.last_lock > s.excl_at then 'an account lock after the exclusive one' end,
                case when s.n_any <> s.n_moded then 'an account lock of unknown mode' end) as problem
       from pg_catalog.pg_proc p
       cross join lateral (select regexp_replace(lower(p.prosrc), '--[^\n]*', '', 'g') as b) c
       cross join lateral (
         select greatest(pg_temp.last_pos(c.b, 'lock_account('), pg_temp.last_pos(c.b, 'require_active_caller(')) as last_lock,
                coalesce((select min(m.at) from (
                   select position(w in c.b) as at
                   from unnest(array['for update', 'for share', 'for no key update', 'for key share',
                                     'update public.', 'delete from public.', 'insert into public.']) w) m
                  where m.at > 0), 0) as row_at,
                coalesce(position(substring(c.b from 'lock_account\([^;]*,\s*false\)') in c.b), 0) as excl_at,
                (length(c.b) - length(replace(c.b, 'lock_account(', ''))) / length('lock_account(') as n_any,
                (select count(*) from regexp_matches(c.b, 'lock_account\([^;]*,\s*(true|false)\)', 'g')) as n_moded
       ) s
       where p.pronamespace in ('public'::regnamespace, 's3_red'::regnamespace)
         and p.oid <> 'public.lock_account(uuid,boolean)'::regprocedure
         and s.last_lock > 0
     ) x
    where x.problem <> ''),
  'ban_user(uuid,uuid): exclusive; delete_my_account(): exclusive; '
  'repair_suspended_jobs(): exclusive; '
  's3_red.after_exclusive(): exclusive, an account lock after the exclusive one; '
  's3_red.comment_hides(): a row lock or write before an account lock; '
  's3_red.exclusive(): exclusive; '
  's3_red.mode_unknown(boolean): an account lock of unknown mode; '
  's3_red.row_first(): a row lock or write before an account lock; '
  's3_red.second_after_row(): a row lock or write before an account lock; '
  's3_red.upper_case(): a row lock or write before an account lock; '
  's3_red.write_first(): a row lock or write before an account lock; '
  'unban_user(uuid): exclusive',
  '3a: every function that takes an account lock (itself or through the guard) takes its last one before its first row lock or write; only the ban, the unban, the deletion and the repair pass take one exclusive, as their last; every lock names its mode; the eight red controls are listed, each for its own reason'
);

-- ---------------------------------------------------------------------------
-- 4. Deleted first: a deleted account is no longer active, also when it was suspended before.
-- ---------------------------------------------------------------------------
select tests.authenticate_as(:'ada');
select public.ban_user(:'bart');
select public.ban_user(:'bea');
select tests.authenticate_as(:'bart');
select public.delete_my_account();
select tests.authenticate_as(:'dee');
select public.delete_my_account();
select tests.clear_auth();
create temp table asked (who text primary key, guard text, banned text);
grant select, insert on asked to authenticated;
select tests.authenticate_as(:'bart');
insert into asked values ('bart', pg_temp.err_of('select public.get_my_profile()'), public.current_user_is_banned()::text);
select tests.authenticate_as(:'bea');
insert into asked values ('bea', pg_temp.err_of('select public.get_my_profile()'), public.current_user_is_banned()::text);
select tests.authenticate_as(:'dee');
insert into asked values ('dee', pg_temp.err_of('select public.get_my_profile()'), public.current_user_is_banned()::text);
select tests.clear_auth();
select is(
  (select string_agg(a.who || ': ' || a.guard || ' / banned=' || a.banned, '; ' order by a.who) from asked a),
  'bart: P0001 | This account is no longer active. | account_inactive / banned=false; '
  'bea: P0001 | This account has been suspended for violating the Brazos community rules. Contact support if you think this is a mistake. | account_suspended / banned=true; '
  'dee: P0001 | This account is no longer active. | account_inactive / banned=false',
  '4a: suspended then deleted reads as deleted (account_inactive, not banned); suspended alone and deleted alone as before'
);
select is(
  (select row(p.banned, p.deleted_at is not null) from public.profiles p where p.id = :'bart'),
  row(true, true),
  '4b: ground truth: the deleted account keeps its ban flag (deletion never launders a ban)'
);

-- ---------------------------------------------------------------------------
-- 6. Accepting again: a standing hire still answers with its job; a cancelled one says so.
-- ---------------------------------------------------------------------------
select tests.authenticate_as(:'cia');
select (public.create_job(p_title := 'S3 cia open', p_description := 'probe row, rolled back', p_category := 'other',
  p_location := 'Probe Area', p_budget_min_cents := 4000, p_budget_max_cents := 6000)).id as jc \gset
select tests.authenticate_as(:'wyn');
select public.create_offer(p_amount_cents := 4500, p_job_id := :'jc', p_message := 'S3 wyn bid') as wbid \gset
select tests.authenticate_as(:'cia');
select is(public.accept_offer(:'wbid'), :'jc'::uuid, '6a: Cia accepts Wyn''s bid');
select tests.authenticate_as(:'wyn');
select is(public.accept_offer(:'wbid'), :'jc'::uuid, '6b: control: accepting again on a hire that stands answers with its job, as before');
select tests.authenticate_as(:'ada');
select public.ban_user(:'cia');
select tests.authenticate_as(:'wyn');
select throws_ok(format($$ select public.accept_offer(%L) $$, :'wbid'),
  'P0001', 'This job was cancelled, so this offer can no longer be accepted.',
  '6c: accepting again after the job was cancelled is refused with a sentence, not answered with the job');
select tests.clear_auth();
select is(
  (select j.status::text || ' / ' || o.status::text from public.jobs j join public.job_offers o on o.id = :'wbid' where j.id = :'jc'),
  'cancelled / accepted',
  '6d: the refusal changed nothing: the job stays cancelled, the offer accepted'
);
select ok(
  (select position('if v_offer.status = ''accepted'' and v_job.status = ''cancelled'' then' in s)
          > position('select * into v_offer from public.job_offers where id = p_offer_id for update;' in s)
      and position('select * into v_offer from public.job_offers where id = p_offer_id for update;' in s) > 0
      and position('if v_offer.status = ''accepted'' and v_job.status = ''cancelled'' then' in s)
          < position('return v_offer.job_id;' in s)
     from (select prosrc as s from pg_proc where oid = 'public.accept_offer(uuid)'::regprocedure) x),
  '6e: the cancelled check sits under the job and offer locks, before the accepted-offer shortcut'
);

-- ---------------------------------------------------------------------------
-- 7. A direct offer takes the worker's account lock too, before it reads the worker.
-- ---------------------------------------------------------------------------
select is(row(pg_temp.account_locks(:'cyd'), pg_temp.account_locks(:'wren')), row(null::text, null::text),
  '7a: before the offer, no account lock is held for Cyd or Wren');
select tests.authenticate_as(:'cyd');
select public.create_offer(p_amount_cents := 4000, p_worker_id := :'wren', p_title := 'S3 direct offer',
  p_description := 'direct probe, rolled back', p_category := 'other', p_location := 'Probe Area') as dof \gset
select tests.clear_auth();
select is(row(pg_temp.account_locks(:'cyd'), pg_temp.account_locks(:'wren')), row('ShareLock'::text, 'ShareLock'::text),
  '7b: a direct offer holds the customer''s account lock (the guard) and the worker''s, shared, until the transaction ends');
select ok(
  (select position('raise exception ''Send either a bid on a job or an offer to a worker, not both'';' in s) > 0
      and position('perform public.lock_account(p_worker_id, true);' in s)
          > position('raise exception ''Send either a bid on a job or an offer to a worker, not both'';' in s)
      and position('perform public.lock_account(p_worker_id, true);' in s) < position('for share' in s)
      and position('perform public.lock_account(p_worker_id, true);' in s) < position('for update' in s)
      and position('perform public.lock_account(p_worker_id, true);' in s)
          < position('if not exists (select 1 from public.profiles p where p.id = p_worker_id) then' in s)
      and position('perform public.lock_account(p_worker_id, true);' in s)
          < position('if not public.job_request_parties_ok(v_actor, p_worker_id) then' in s)
     from (select prosrc as s from pg_proc
            where oid = 'public.create_offer(integer,uuid,text,uuid,text,text,text,text,jsonb,jsonb,double precision,double precision,uuid)'::regprocedure) x),
  '7c: the worker''s account lock comes after the posting checks (amount, bid or offer, message, posting paused) and before the branch, so before any row lock and before the worker is read; the direct offer''s own checks come after it'
);

-- ---------------------------------------------------------------------------
-- 8. A ban voids the unpaid tips waiting for the suspended worker, so a tip sheet opened before the
--    ban cannot pay him: a voided row with an intent goes to the cancel queue, and a charge that lands
--    anyway is refunded in full (funded_after_void, 320 T5). FIXTURE SURGERY, DECLARED: the done jobs,
--    their released payments and the tip rows are raw rows by the runner, in the shapes approval and
--    begin_tip_payment reach (320 and 471 prove those writers).
-- ---------------------------------------------------------------------------
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)
values (:'cole', 'S3 tip intent', :'tess', 'completed', now() - interval '1 day') returning id as tj1 \gset
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)
values (:'cole', 'S3 tip no intent', :'tess', 'completed', now() - interval '1 day') returning id as tj2 \gset
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)
values (:'cole', 'S3 tip held', :'tess', 'completed', now() - interval '1 day') returning id as tj3 \gset
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)
values (:'cole', 'S3 tip other worker', :'tad', 'completed', now() - interval '1 day') returning id as tj4 \gset
insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents, provider, provider_ref, status,
                             release_requested_at, transfer_cents, release_reason, released_at)
select j.id, :'cole', j.assigned_worker_id, 4800, 480, 300, 'stripe', 'pi_s3_job_' || right(j.id::text, 6), 'released',
       now() - interval '2 hours', 4320, 'approved', now() - interval '1 hour'
  from public.jobs j where j.id in (:'tj1', :'tj2', :'tj3', :'tj4');
insert into public.payments (job_id, payer_id, payee_id, kind, amount_cents, platform_fee_cents, customer_fee_cents,
                             provider, provider_ref, status, funding_due_at, held_at)
values (:'tj1', :'cole', :'tess', 'tip', 500, 0, 0, 'stripe', 'pi_s3_tip1', 'unfunded', now() + interval '24 hours', null),
       (:'tj2', :'cole', :'tess', 'tip', 500, 0, 0, 'stripe', null,         'unfunded', now() + interval '24 hours', null),
       (:'tj3', :'cole', :'tess', 'tip', 500, 0, 0, 'stripe', 'pi_s3_tip3', 'held',     null,                       now() - interval '1 hour'),
       (:'tj4', :'cole', :'tad',  'tip', 500, 0, 0, 'stripe', 'pi_s3_tip4', 'unfunded', now() + interval '24 hours', null);
select tests.authenticate_as(:'ada');
select lives_ok(format($$ select public.ban_user(%L) $$, :'tess'), '8a: the admin suspends Tess');
select tests.clear_auth();
select is(
  (select string_agg(j.title || ': ' || p.status::text || ' / ' || coalesce(p.last_error, '-')
                     || ' / cancel queue ' || (p.id in (select q.id from public.intents_to_cancel q))::text, '; ' order by j.title)
     from public.payments p join public.jobs j on j.id = p.job_id
    where p.kind = 'tip' and j.id in (:'tj1', :'tj2', :'tj3', :'tj4')),
  'S3 tip held: held / - / cancel queue false; '
  'S3 tip intent: voided / worker suspended before the tip was paid / cancel queue true; '
  'S3 tip no intent: voided / worker suspended before the tip was paid / cancel queue false; '
  'S3 tip other worker: unfunded / - / cancel queue false',
  '8b: the suspended worker''s unpaid tips are voided (the one with an intent is offered for cancel); a tip already held and another worker''s tip are untouched'
);
select is(
  (select string_agg(j.title || ' ' || j.status::text || ' ' || p.status::text, ', ' order by j.title)
     from public.payments p join public.jobs j on j.id = p.job_id
    where p.kind = 'job_payment' and j.id in (:'tj1', :'tj2', :'tj3')),
  'S3 tip held completed released, S3 tip intent completed released, S3 tip no intent completed released',
  '8c: the done jobs and their released payments are as they were (a ban never claws money back)'
);

-- ---------------------------------------------------------------------------
-- 9. The payout account (the service role's save, connect-onboarding): under the account lock, and
--    never for a suspended or a deleted account. The runner stands in for the service role.
-- ---------------------------------------------------------------------------
select tests.set_payouts(u, 'none') from unnest(array[:'sam', :'sib', :'sly']::uuid[]) u;
select tests.authenticate_as(:'ada');
select public.ban_user(:'sib');
select tests.authenticate_as(:'sly');
select public.delete_my_account();
select tests.clear_auth();
select is(pg_temp.account_locks(:'sam'), null, '9a: before the save, no account lock is held for Sam');
select is(public.set_payment_account(:'sam', 'acct_s3_sam'), 'acct_s3_sam', '9b: control: an active account''s payout account is saved');
select is(pg_temp.account_locks(:'sam'), 'ShareLock', '9c: the save holds the account''s lock, shared');
select is(
  pg_temp.err_of(format($$ select public.set_payment_account(%L, 'acct_s3_sib') $$, :'sib')) || ' / '
  || pg_temp.err_of(format($$ select public.set_payment_account(%L, 'acct_s3_sly') $$, :'sly')),
  'P0001 | set_payment_account: the account is not active |  / P0001 | set_payment_account: the account is not active | ',
  '9d: a suspended and a deleted account get no payout account (connect-onboarding answers its own error)'
);
select is(
  (select count(*) from public.payment_accounts where user_id in (:'sib', :'sly')),
  0::bigint,
  '9e: the refusals wrote nothing'
);
-- The order in the body: the lock before the account is read and before the row is written. Red
-- control: the same body with the lock moved after the write.
create function s3_red.spa_late(p_user_id uuid, p_account_id text) returns text language plpgsql as $f$
begin
  insert into public.payment_accounts as a (user_id, stripe_account_id) values (p_user_id, p_account_id);
  if not exists (select 1 from public.profiles p where p.id = p_user_id) then return null; end if;
  perform public.lock_account(p_user_id, true);
  return p_account_id;
end
$f$;
create function pg_temp.spa_order_ok(p_fn regprocedure) returns boolean language sql as $$
  select position('perform public.lock_account(p_user_id, true);' in p.prosrc) > 0
     and position('perform public.lock_account(p_user_id, true);' in p.prosrc) < position('from public.profiles p' in p.prosrc)
     and position('perform public.lock_account(p_user_id, true);' in p.prosrc) < position('insert into public.payment_accounts' in p.prosrc)
    from pg_catalog.pg_proc p where p.oid = p_fn
$$;
select is(
  row(pg_temp.spa_order_ok('public.set_payment_account(uuid,text)'::regprocedure), pg_temp.spa_order_ok('s3_red.spa_late(uuid,text)'::regprocedure)),
  row(true, false),
  '9f: set_payment_account takes the account lock before it reads the account and before it writes the row; the red control (lock after the write) is refused'
);

-- ---------------------------------------------------------------------------
-- 10. ban_user, three more refusals and one more void. FIXTURE SURGERY, DECLARED: the done jobs,
--     their payments, the tip and the report are raw rows by the runner (320, 471 and 509 prove
--     those writers).
--   a. A suspended CUSTOMER's unpaid tip is voided too, so his open tip sheet cannot pay after it.
--   b. An admin cannot suspend the other party of his own job while its money is not settled.
--   c. No account named: nothing happens, the report stays open.
-- ---------------------------------------------------------------------------
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)
values (:'cas', 'S3 tip by cas', :'tim', 'completed', now() - interval '1 day') returning id as tj5 \gset
insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents, provider, provider_ref, status,
                             release_requested_at, transfer_cents, release_reason, released_at)
values (:'tj5', :'cas', :'tim', 4800, 480, 300, 'stripe', 'pi_s3_job_cas', 'released',
        now() - interval '2 hours', 4320, 'approved', now() - interval '1 hour');
insert into public.payments (job_id, payer_id, payee_id, kind, amount_cents, platform_fee_cents, customer_fee_cents,
                             provider, provider_ref, status, funding_due_at)
values (:'tj5', :'cas', :'tim', 'tip', 500, 0, 0, 'stripe', 'pi_s3_tip5', 'unfunded', now() + interval '24 hours');
select tests.authenticate_as(:'ada');
select public.ban_user(:'cas');
select tests.clear_auth();
select is(
  (select p.status::text || ' / ' || coalesce(p.last_error, '-') || ' / cancel queue '
          || (p.id in (select q.id from public.intents_to_cancel q))::text
     from public.payments p where p.job_id = :'tj5' and p.kind = 'tip'),
  'voided / customer suspended before the tip was paid / cancel queue true',
  '10a: a suspended customer''s unpaid tip is voided and offered for cancel'
);

-- Ada is the hired worker of Cal's done job (held money) and of Cob's (released money).
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)
values (:'cal', 'S3 ada works for cal', :'ada', 'completed', now() - interval '1 day') returning id as ja1 \gset
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)
values (:'cob', 'S3 ada works for cob', :'ada', 'completed', now() - interval '1 day') returning id as ja2 \gset
insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents, provider, provider_ref, status, held_at)
values (:'ja1', :'cal', :'ada', 8000, 800, 600, 'stripe', 'pi_s3_ada1', 'held', now() - interval '1 day');
insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents, provider, provider_ref, status,
                             release_requested_at, transfer_cents, release_reason, released_at, transfer_ref)
values (:'ja2', :'cob', :'ada', 8000, 800, 600, 'stripe', 'pi_s3_ada2', 'released',
        now() - interval '2 hours', 7200, 'approved', now() - interval '1 hour', 'tr_s3_ada2');
insert into public.reports (reporter_id, reported_id, reason, description)
values (:'ada', :'cob', 'other', 'S3 probe report') returning id as rep \gset
select tests.authenticate_as(:'ada');
select throws_ok(format($$ select public.ban_user(%L) $$, :'cal'),
  'P0001', 'You have a job with this person whose money is not settled yet, so you cannot suspend them. Ask your developer.',
  '10b: an admin cannot suspend the customer of his own done job while its payment is held');
select lives_ok(format($$ select public.ban_user(%L) $$, :'cob'),
  '10c: control: the same with the job''s money released, the suspension goes through');
select throws_ok(format($$ select public.ban_user(null, %L) $$, :'rep'),
  'P0001', 'Choose an account to suspend.',
  '10d: a suspension that names no account is refused');
select tests.clear_auth();
select is(
  (select string_agg(p.full_name || '=' || p.banned::text, ', ' order by p.full_name)
     from public.profiles p where p.id in (:'cal', :'cob'))
  || ' / report ' || (select r.status from public.reports r where r.id = :'rep'),
  'Cal Client=false, Cob Client=true / report open',
  '10e: the refused suspension changed nothing, and the report that named no account stays open'
);

-- ---------------------------------------------------------------------------
-- 11. unban_user: under the account lock, exclusive (an unban and a guarded call of the same person
--     take turns), and never an unban that would release a held payment at once. FIXTURE SURGERY,
--     DECLARED: Uri's suspension is banned = true set by the runner (a state ban_user leaves); the
--     done jobs and their held payments are raw rows (471, 509).
-- ---------------------------------------------------------------------------
update public.profiles set banned = true where id = :'uri';                                         -- SURGERY
select is(pg_temp.account_locks(:'uri'), null, '11a: before the unban, no account lock is held for Uri');
select tests.authenticate_as(:'ada');
select public.unban_user(:'uri');
select tests.clear_auth();
select is(pg_temp.account_locks(:'uri'), 'ExclusiveLock', '11b: unban_user holds the account''s lock, exclusive, as a ban and a deletion do');

-- Una's done job is past its review window (completed 10 days ago); Ula's is not (1 hour ago). Both
-- are suspended after the work was marked complete, so each payment is held for an admin's decision.
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at, completion_told_at)
values (:'una', 'S3 una done', :'tim', 'completed', now() - interval '10 days', now() - interval '10 days') returning id as ju1 \gset
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at, completion_told_at)
values (:'ula', 'S3 ula done', :'tim', 'completed', now() - interval '1 hour', now() - interval '1 hour') returning id as ju2 \gset
insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents, provider, provider_ref, status, held_at)
values (:'ju1', :'una', :'tim', 8000, 800, 600, 'stripe', 'pi_s3_una', 'held', now() - interval '11 days'),
       (:'ju2', :'ula', :'tim', 8000, 800, 600, 'stripe', 'pi_s3_ula', 'held', now() - interval '2 hours');
select tests.authenticate_as(:'ada');
select public.ban_user(:'una');
select public.ban_user(:'ula');
select throws_ok(format($$ select public.unban_user(%L) $$, :'una'),
  'P0001', 'This person has a finished job whose payment waits for a decision. Decide it on Needs Attention first, then unsuspend them.',
  '11c: an unban that would release a held payment at once (its review window is over) is refused');
select lives_ok(format($$ select public.unban_user(%L) $$, :'ula'),
  '11d: an unban while the review window is still ahead goes through');
select tests.clear_auth();
select is(
  (select string_agg(p.full_name || '=' || p.banned::text, ', ' order by p.full_name) from public.profiles p where p.id in (:'una', :'ula'))
  || ' / ' || (select (public.auto_approval_deadline(:'ju2') > now())::text)
  || ' / ' || (select string_agg(p.status::text || ' ' || (p.release_requested_at is null)::text, ', ' order by p.job_id = :'ju2')
                 from public.payments p where p.job_id in (:'ju1', :'ju2')),
  'Ula Client=false, Una Client=true / true / held true, held true',
  '11e: the refused unban changed nothing; Ula''s payment waits for the review window again; neither payment was released'
);
-- Brazos decides Una's payment (resolve_job_dispute, the decision admin_decide_line makes, run by the
-- runner as the developer's path), then the unban goes through.
select public.resolve_job_dispute(:'ju1', 'worker', 'S3 probe decision');
select tests.authenticate_as(:'ada');
select lives_ok(format($$ select public.unban_user(%L) $$, :'una'),
  '11f: once the held payment is decided, the unban goes through');
select tests.clear_auth();

-- ---------------------------------------------------------------------------
-- 12. accept_offer: someone who is not a party of the offer is refused before any lock. FIXTURE
--     SURGERY, DECLARED: Kit's post and Kip's bid are raw rows by the runner, so that neither of the
--     two ever called anything in this transaction (their own guard would hold their locks).
-- ---------------------------------------------------------------------------
insert into public.jobs (client_id, title, description, category, location, budget_cents, status, visibility)   -- SURGERY
values (:'kit', 'S3 kit open', 'probe row, rolled back', 'other', 'Probe Area', 5000, 'open', 'open_market') returning id as jk \gset
select gen_random_uuid() as kof \gset
insert into public.job_offers (id, job_id, offer_type, root_offer_id, customer_id, worker_id, author_id, awaiting_id,
                               amount_cents, status)                                                              -- SURGERY
values (:'kof', :'jk', 'marketplace_bid', :'kof', :'kit', :'kip', :'kip', :'kit', 4500, 'pending');
select tests.authenticate_as(:'zed');
select is(pg_temp.err_of(format('select public.accept_offer(%L)', :'kof')), 'P0001 | Offer not found | ',
  '12a: a stranger who names an offer is refused with the same sentence as before');
select tests.clear_auth();
-- (A refused call's locks end with it, so one session cannot see whether it took them: 12c reads the
-- order in the body.)
select ok(
  (select position('if v_job.id is null or v_actor not in (v_customer, v_worker) then' in s) > 0
      and position('if v_job.id is null or v_actor not in (v_customer, v_worker) then' in s)
          < position('perform public.lock_account(least(v_customer, v_worker), true);' in s)
     from (select prosrc as s from pg_proc where oid = 'public.accept_offer(uuid)'::regprocedure) x),
  '12b: accept_offer checks that the caller is a party right after its plain read, before the account locks'
);

-- ---------------------------------------------------------------------------
-- 5. A read-only transaction (PostgREST runs a stable call so): the guard's shared lock is no write.
--    Last, because nothing after it may write.
-- ---------------------------------------------------------------------------
set local transaction_read_only = on;
select tests.authenticate_as(:'ola');
select lives_ok($$ select count(*) from public.get_my_profile() $$,
  '5a: a stable guarded reader answers an active caller in a read-only transaction');
select tests.authenticate_as(:'bea');
select is(pg_temp.err_of('select public.get_my_profile()'),
  'P0001 | This account has been suspended for violating the Brazos community rules. Contact support if you think this is a mistake. | account_suspended',
  '5b: and refuses a suspended caller there, as anywhere');
select tests.clear_auth();
select is(pg_temp.account_locks(:'ola'), 'ShareLock', '5c: the read-only call took the caller''s account lock, shared');

select * from finish();
rollback;
