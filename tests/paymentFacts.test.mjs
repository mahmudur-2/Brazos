import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

/**
 * S6 (root C, 20261128050000_start_finish_release.sql) — the server keeps what the screen showed, and
 * the screen shows the server's fact:
 *   - the customer's cancel sends the fee its confirm showed (cancel_job_within_fee), so a fee that
 *     rose meanwhile is refused instead of taken;
 *   - job_payment_facts beside the payment row: an issue can still be reported (until the transfer
 *     starts), a card dispute open or lost, the payout less what was taken back;
 *   - the captions say those facts.
 */
const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (path) => readFileSync(join(root, path), 'utf8');
const rules = await import(pathToFileURL(join(root, 'lib/paymentRules.ts')).href);
const { paymentCaption } = await import(pathToFileURL(join(root, 'lib/moneyCopy.ts')).href);
const { cancelFeeLimitCents, canOfferIssueReport } = rules;

// lib/payments.ts and lib/jobs.ts, loaded with their supabase import stubbed (as payoutPromise.test.mjs does).
const stub = { rpc: () => { throw new Error('no RPC'); } };
globalThis.__payment_facts_supabase = stub;
let paymentsJs = stripTypeScriptTypes(read('lib/payments.ts'), { mode: 'strip' });
const jobsJs = stripTypeScriptTypes(read('lib/jobs.ts'), { mode: 'strip' });
const fbStart = jobsJs.indexOf('export function formatBudget');
const formatBudgetSource = jobsJs.slice(fbStart, jobsJs.indexOf('\n}', fbStart) + 2);
for (const [from, to] of [
  ["import { supabase } from './supabase';", 'const supabase = globalThis.__payment_facts_supabase;'],
  ["from './paymentRules';", `from '${pathToFileURL(join(root, 'lib/paymentRules.ts')).href}';`],
  ["import { formatBudget } from './jobs';", formatBudgetSource],
]) {
  assert.ok(paymentsJs.includes(from), `expected the import: ${from}`);
  paymentsJs = paymentsJs.replace(from, () => to);
}
const { fetchJobPaymentState } = await import(
  'data:text/javascript;charset=utf-8;base64,' + Buffer.from(paymentsJs, 'utf8').toString('base64')
);

test('S6 · the cancel sends the fee its confirm showed: none on a free one, the figure on a fee, no limit when no figure was shown', () => {
  assert.equal(cancelFeeLimitCents({ kind: 'no_charge' }), 0);
  assert.equal(cancelFeeLimitCents({ kind: 'free', refundCents: 8600, nearBoundary: false }), 0);
  assert.equal(cancelFeeLimitCents({ kind: 'worker_no_show', refundCents: 8600 }), 0);
  assert.equal(cancelFeeLimitCents({ kind: 'fee', feeCents: 1600, refundCents: 7000, nearBoundary: false }), 1600);
  assert.equal(cancelFeeLimitCents(null), null);
});

test('S6 · the customer\'s cancel goes through cancel_job_within_fee with that limit; the worker\'s keeps cancel_job', () => {
  const jobs = read('lib/jobs.ts');
  assert.match(jobs, /\.rpc\('cancel_job_within_fee', \{ p_job_id: jobId, p_max_fee_cents: maxFeeCents \}\)/);
  const screen = read('screens/ClientJobDetailScreen.tsx');
  assert.match(screen, /cancelJobWithinFee\(cancelledJobId, cancelFeeLimitCents\(preview\)\)/);
  assert.doesNotMatch(screen, /cancelJob\(cancelledJobId, 'customer_cancelled'\)/);
  assert.match(read('screens/WorkerJobScreen.tsx'), /cancelJob\(job\.id, reason\)/);
});

test('S6 · "Report an Issue" follows the server: after an automatic approval while no transfer began, not once one began; unknown keeps the old rule', () => {
  const held = { status: 'held', release_requested_at: null };
  const approved = { status: 'held', release_requested_at: '2026-11-28T10:00:00Z' };
  assert.equal(canOfferIssueReport({ ...approved, issueReportable: true }, false), true);
  assert.equal(canOfferIssueReport({ ...approved, issueReportable: false }, false), false);
  assert.equal(canOfferIssueReport({ ...held, issueReportable: false }, false), false);
  assert.equal(canOfferIssueReport({ ...held, issueReportable: true }, true), false, 'an open report is shown, not a new one');
  // The facts read failed (undefined): the rule before S6, held and not approved.
  assert.equal(canOfferIssueReport(held, false), true);
  assert.equal(canOfferIssueReport(approved, false), false);
  assert.equal(canOfferIssueReport(null, false), false);
});

test('S6b · "Report an Issue" is never offered beside a payment that is no longer held, whatever an older facts read said', () => {
  for (const status of ['released', 'paid_out', 'refunded', 'partially_refunded']) {
    assert.equal(canOfferIssueReport({ status, release_requested_at: null, issueReportable: true }, false), false, status);
  }
  assert.equal(canOfferIssueReport({ status: 'held', release_requested_at: null, issueReportable: true }, false), true, 'control');
});

test('S6b · a finished job held for a Brazos review: the worker reads the existing review sentence, not "waiting on the customer"', () => {
  const screen = read('screens/WorkerJobScreen.tsx');
  const hold = screen.indexOf("if (payment.reviewHold) return 'This job’s payment is held until Brazos reviews it.';");
  assert.ok(hold > 0, 'the review hold of a finished job has its sentence');
  assert.ok(hold < screen.indexOf("if (lifecycle === 'awaiting_approval') {"), 'before the waiting sentence');
});

test('S6 · a card dispute: the held captions say the bank, never "released when the work is approved"', () => {
  const facts = { status: 'held' };
  assert.equal(paymentCaption({ ...facts, cardDispute: 'open' }, 'customer'), 'Held — your bank is reviewing this payment');
  assert.equal(paymentCaption({ ...facts, cardDispute: 'lost' }, 'customer'), 'Held — your bank returned part of this charge; Brazos decides the rest');
  assert.equal(paymentCaption({ ...facts, cardDispute: 'open' }, 'worker'), 'Held — Brazos is reviewing this payment');
  assert.equal(paymentCaption({ ...facts, cardDispute: 'lost' }, 'worker'), 'Held — Brazos is reviewing this payment');
  assert.equal(paymentCaption(facts, 'customer'), 'Held in protection — released when the work is approved', 'control');
  // A failed refund still comes first for the customer.
  assert.equal(paymentCaption({ ...facts, cardDispute: 'open', refundFailed: true }, 'customer'), 'Refund didn’t go through — Brazos will arrange it');
});

test('S6 · a payout taken back: the worker\'s caption says so; the customer\'s is unchanged', () => {
  assert.equal(paymentCaption({ status: 'released', payoutTakenBack: 'part' }, 'worker'), 'Part of this payout was taken back');
  assert.equal(paymentCaption({ status: 'paid_out', payoutTakenBack: 'all' }, 'worker'), 'This payout was taken back');
  assert.equal(paymentCaption({ status: 'released', payoutTakenBack: 'part' }, 'customer'), 'Paid');
  assert.equal(paymentCaption({ status: 'released' }, 'worker'), 'You received', 'control');
});

test('S6 · fetchJobPaymentState puts job_payment_facts on its own row; a failed or other read leaves them unknown', async () => {
  const row = { id: 'pay-1', job_id: 'job-1', status: 'held', release_requested_at: null };
  const FACTS = { payment_id: 'pay-1', issue_reportable: true, card_dispute: 'lost', net_transferred_cents: 5200, review_hold: true };
  const answers = {
    facts: () => Promise.resolve({ data: FACTS, error: null }),
    other: () => Promise.resolve({ data: { ...FACTS, payment_id: 'pay-2' }, error: null }),
    missing: () => Promise.resolve({ data: null, error: { message: 'Could not find the function public.job_payment_facts' } }),
    throws: () => { throw new Error('no client'); },
  };
  for (const [how, answer] of Object.entries(answers)) {
    stub.rpc = (name) => {
      if (name === 'job_payment_state') return Promise.resolve({ data: row, error: null });
      if (name === 'my_payouts_on_their_way') return Promise.resolve({ data: [], error: null });
      if (name === 'job_payment_facts') return answer();
      throw new Error(`unexpected RPC ${name}`);
    };
    const { data, error } = await fetchJobPaymentState('job-1');
    assert.equal(error, null, `${how}: the payment read stands`);
    if (how === 'facts') {
      assert.equal(data.issueReportable, true);
      assert.equal(data.cardDispute, 'lost');
      assert.equal(data.netTransferredCents, 5200);
      assert.equal(data.reviewHold, true);
    } else {
      assert.equal(data.issueReportable, undefined, `${how}: unknown`);
      assert.equal(data.cardDispute, undefined, `${how}: unknown`);
      assert.equal(data.netTransferredCents, undefined, `${how}: unknown`);
      assert.equal(data.reviewHold, undefined, `${how}: unknown`);
    }
  }
  stub.rpc = () => { throw new Error('no RPC'); };
});
