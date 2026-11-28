-- 510_app_rpc_rights.sql — S9: every function the app calls by name (`.rpc('<name>')` in lib/ and
-- hooks/) exists in public and a signed-in user (authenticated) may run it. A migration that replaces
-- such a function and then takes the right away turns this file red on the local build, which both
-- pipelines run before they write (staging.yml local, production.yml local). tests/hardening.test.mjs
-- keeps the list a superset of the names the app calls. Everything rolls back; no commit.
\set tests_included 1
\ir _helpers.sql

begin;
set local search_path = public, extensions, pg_temp;
select plan(55);

select ok(
  exists (
    select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace
     where s.nspname = 'public' and p.proname = name
       and has_function_privilege('authenticated', p.oid, 'EXECUTE')),
  'authenticated may run ' || name || ', which the app calls')
from unnest(array[
  'accept_legal_documents',
  'accept_offer',
  'account_deletion_blockers',
  'admin_attention',
  'admin_decide_issue',
  'admin_decide_line',
  'admin_open_reports_v2',
  'ban_user',
  'cancel_job',
  'cancel_job_within_fee',
  'client_job_stats',
  'counter_offer',
  'create_job',
  'create_offer',
  'create_review',
  'current_user_is_banned',
  'decline_offer',
  'delete_my_account',
  'dismiss_report',
  'drop_series_worker',
  'get_my_active_mode',
  'get_my_profile',
  'is_profile_active',
  'job_hotspots',
  'job_offer_count',
  'job_offer_counts',
  'job_payment_facts',
  'job_payment_state',
  'jobs_in_cell',
  'jobs_within_radius',
  'mark_direct_thread_read',
  'mark_worker_arrival',
  'messaging_unlocked',
  'my_payouts_on_their_way',
  'my_payouts_status',
  'my_pending_offers',
  'open_job_dispute',
  'profile_review_summaries',
  'profile_review_summary',
  'profile_reviews',
  'quote_job_price',
  'register_push_token',
  'release_job_payment',
  'report_running_late',
  'set_active_mode',
  'start_job_series',
  'stop_job_series',
  'transition_job_status',
  'unban_user',
  'unsend_message',
  'update_job_details',
  'update_my_profile',
  'withdraw_job_dispute',
  'withdraw_offer',
  'worker_job_stats'
]) as name;

select * from finish();
rollback;
