import assert from 'node:assert/strict';
import { stripTypeScriptTypes } from 'node:module';
import { join } from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import { loadModule, read, root } from './loadModule.mjs';

/**
 * A2 (night 2026-11-28) — THE APP SAYS ONLY TRUE WORDS ABOUT MONEY AND STATE. Each test runs the
 * real module, or the screen's own code extracted as written (the repo's pattern where a screen
 * holds the rule), on the state the Codex audit named, and asserts the words follow that state.
 */
const src = (rel) => read(rel).replace(/\r\n/g, '\n');
const flat = (rel) => src(rel).replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|\s)\/\/[^\n]*/g, '$1').replace(/\s+/g, ' ');
const once = (rel, re) => {
  const m = flat(rel).match(re);
  assert.ok(m, `${rel}: ${re.source.slice(0, 70)}`);
  return m[1];
};
/** An expression from a screen, its TypeScript stripped, as a function of the names it reads. */
const expr = (code, names) => {
  const js = stripTypeScriptTypes(`const __v = ${code};`, { mode: 'strip' });
  return new Function(...names, `${js}\nreturn __v;`);
};

const rules = await import(pathToFileURL(join(root, 'lib/paymentRules.ts')).href);
const stripeRules = await import(pathToFileURL(join(root, 'lib/payments/stripeRules.ts')).href);
const money = await import(pathToFileURL(join(root, 'lib/moneyCopy.ts')).href);
const { earningsRowMeta } = await import(pathToFileURL(join(root, 'lib/earningsCopy.ts')).href);
const NO_CHARGE_CLAIM = /nothing (was|has been) (charged|taken)|not charged/i;

// ---------------------------------------------------------------------------
// P8-10: after the sheet was shown, the app cannot know nothing was charged.
// ---------------------------------------------------------------------------
async function loadStripe(vendor) {
  const originalRequire = globalThis.require;
  globalThis.require = () => vendor;
  try {
    return await loadModule('lib/payments/stripe.ts', {
      '../../config/env': { env: { EXPO_PUBLIC_STRIPE_PUBLISHABLE_KEY: 'publishable-for-the-test' } },
      '../errorMessage': { userMessage: (m) => (typeof m === 'string' ? m : m?.message ?? '') },
      '../payments': { validatePayoutsOnboardingResponse: () => null, validatePayoutsStatusResponse: () => null },
      '../supabase': { supabase: null },
      './stripeRules': stripeRules,
    });
  } finally {
    globalThis.require = originalRequire;
  }
}
const SESSION = { customerId: 'cus', ephemeralKeySecret: 'ek', clientSecret: 'cs' };

test('P8-10: a sheet that was shown and then failed with no sentence, or threw, never says nothing was charged', async () => {
  const thrown = await loadStripe({
    initStripe: async () => {},
    initPaymentSheet: async () => ({}),
    presentPaymentSheet: async () => {
      throw new Error('the reply was lost after the customer confirmed');
    },
  });
  const afterShow = await thrown.presentCheckoutSheet(SESSION);
  assert.equal(afterShow.outcome, 'failed');
  assert.doesNotMatch(afterShow.error.message, NO_CHARGE_CLAIM, 'shown, then thrown: the outcome is unknown');
  assert.equal(afterShow.error.message, stripeRules.SHEET_FAILED_FALLBACK);

  const silent = await loadStripe({
    initStripe: async () => {},
    initPaymentSheet: async () => ({}),
    presentPaymentSheet: async () => ({ error: { code: 'Failed', message: '' } }),
  });
  const noSentence = await silent.presentCheckoutSheet(SESSION);
  assert.doesNotMatch(noSentence.error.message, NO_CHARGE_CLAIM, 'shown, then failed with no sentence: the outcome is unknown');

  // The control: a sheet that was never shown charged nothing, and says so.
  const unshown = await loadStripe({
    initStripe: async () => {},
    initPaymentSheet: async () => {
      throw new Error('init failed');
    },
    presentPaymentSheet: async () => assert.fail('never presented'),
  });
  assert.deepEqual(await unshown.presentCheckoutSheet(SESSION), { outcome: 'failed', error: { message: unshown.SHEET_UNSHOWN_MESSAGE } });
});

// ---------------------------------------------------------------------------
// P8-11: "charged" only once the ledger says so.
// ---------------------------------------------------------------------------
test('P8-11: Checkout names the total "charged" only on a held payment', () => {
  const inner = once('screens/CheckoutScreen.tsx', /<Text style=\{styles\.totalLabel\}>(.*?)<\/Text>/);
  const label = (held) => (inner.startsWith('{') ? expr(inner.slice(1, -1), ['held'])(held) : inner.trim());
  assert.doesNotMatch(label(false), /charged/i, 'before paying');
  assert.equal(label(false), 'Total to Pay');
  assert.equal(label(true), 'Total Charged to Your Card');
});

test('P8-11: the tip timeout does not say the card was charged', () => {
  const branch = once('screens/ReviewAndTipScreen.tsx', /tipView === 'timeout' \? \( <> <Text style=\{styles\.cardNote\}>(.*?)<\/Text>/);
  assert.doesNotMatch(branch, /charged/i);
  assert.equal(branch.trim(), 'The app hasn’t seen the tip confirm yet. Check again shortly — once it confirms, the tip shows here.');
});

// ---------------------------------------------------------------------------
// P8-12, P8-15: the Earnings line says only what the ledger recorded.
// ---------------------------------------------------------------------------
const F = { countdown: () => 'Sat at 3 PM', timeAgo: () => '2 h ago' };
const NOW = Date.parse('2026-09-05T12:00:00Z');

test('P8-12: a released row is sent to the payout account; no bank leg is claimed', () => {
  const line = earningsRowMeta({ status: 'released', released_at: '2026-09-05T10:00:00Z', releaseDeadlineMs: null }, NOW, F);
  assert.doesNotMatch(line, /bank/i);
  assert.equal(line, 'Released 2 h ago — sent to your payout account');
  assert.equal(
    earningsRowMeta({ status: 'released', release_reason: 'auto_approved', released_at: '2026-09-05T10:00:00Z', releaseDeadlineMs: null }, NOW, F),
    'Released (auto) 2 h ago — sent to your payout account'
  );
});

test('P8-15: a failed refund is never "on its way"; an arranged one says it was made another way', () => {
  const cancelled = { status: 'held', refund_cents: 5000, transfer_cents: 0, job_status: 'cancelled', releaseDeadlineMs: null };
  assert.equal(earningsRowMeta(cancelled, NOW, F), 'Refund on its way to the customer', 'the control: a queued refund');
  assert.equal(earningsRowMeta({ ...cancelled, refundFailed: true }, NOW, F), 'Refund to the customer didn’t go through — Brazos will arrange it');
  assert.equal(earningsRowMeta({ ...cancelled, refundArranged: true }, NOW, F), 'Refunded to the customer another way');

  // The screen hands the two facts in, from the one predicates.
  const object = once('screens/EarningsScreen.tsx', /\{earningsRowMeta\( (\{ status: row\.status,.*?\}), nowMs,/);
  const factsOf = expr(object, ['row', 'isRefundFailureRecorded', 'releaseDeadlineMs', 'payoutSetupNotice', 'payouts', 'isPayoutOnItsWay', 'isRefundFailed', 'isRefundArranged']);
  const row = { status: 'held', kind: 'job_payment', refund_cents: 5000, transfer_cents: 0, job_status: 'cancelled', refund_failed_at: '2026-09-05T10:00:00Z', refund_arranged_at: null };
  const facts = factsOf(row, () => true, () => null, () => null, 'enabled', () => false, rules.isRefundFailed, rules.isRefundArranged);
  assert.equal(earningsRowMeta(facts, NOW, F), 'Refund to the customer didn’t go through — Brazos will arrange it');
});

// ---------------------------------------------------------------------------
// P8-14: a cancelled job is never "confirmed".
// ---------------------------------------------------------------------------
const CHECKOUT_NAMES = ['missing', 'goBackOrHome', 'paymentsMode', 'stripe', 'stripeReady', 'STRIPE_UNAVAILABLE_MESSAGE', 'isOwner', 'job',
  'paymentLoaded', 'paymentError', 'payment', 'isHeld', 'hiredLabel', 'cardsRead', 'loadPayment', 'phase'];

test('P8-14: Checkout shows no held page and no "Job Confirmed" on a cancelled job whose refund is queued', () => {
  const state = expr(once('screens/CheckoutScreen.tsx', /const state: ScreenState = (.*?); const held =/), CHECKOUT_NAMES);
  const run = (job, payment) =>
    state(false, () => {}, 'stripe', true, () => true, '', true, job, true, null, payment, rules.isHeld, 'Cancelled', true, () => {}, 'idle');
  const refunding = { status: 'held', refund_cents: 5000 };
  const cancelled = run({ status: 'cancelled', assigned_worker_id: 'w' }, refunding);
  assert.equal(cancelled.kind, 'empty', 'a cancelled job does not keep the held page');
  assert.equal(cancelled.title, 'Cancelled');
  // The controls: a held job past assigned keeps its page; an assigned one checks out.
  assert.equal(run({ status: 'in_progress', assigned_worker_id: 'w' }, { status: 'held' }).kind, 'ready');
  assert.equal(run({ status: 'assigned', assigned_worker_id: 'w' }, { status: 'held' }).kind, 'ready');
});

test('P8-14: Job Confirmed does not celebrate a payment whose refund is queued', () => {
  const confirmed = expr(once('screens/JobConfirmedScreen.tsx', /const confirmed = (.*?);/), ['payment', 'isHeld', 'isRefundQueued']);
  assert.equal(confirmed({ status: 'held', refund_cents: 5000 }, rules.isHeld, rules.isRefundQueued), false);
  assert.equal(confirmed({ status: 'held', refund_cents: null }, rules.isHeld, rules.isRefundQueued), true, 'the control');

  const state = expr(once('screens/JobConfirmedScreen.tsx', /const state: ScreenState = (.*?); return \(/),
    ['loaded', 'error', 'load', 'payment', 'isRefundQueued', 'navigation', 'job', 'goBackOrHome']);
  const shown = state(true, null, () => {}, { status: 'held', refund_cents: 5000 }, rules.isRefundQueued, { replace: () => {} }, {}, () => {});
  assert.doesNotMatch(shown.body, /authorized|Finish checkout/, 'a refunded payment is not an unfinished checkout');
  assert.equal(shown.body, 'A refund of this payment has started. The job page shows where it stands.');
  assert.equal(shown.actionLabel, 'Back to the Job');
});

// ---------------------------------------------------------------------------
// P8-16: automatic approval releases too; a Brazos decision is not the customer's approval.
// ---------------------------------------------------------------------------
test('P8-16: the held captions and the checkout line do not say only the customer’s approval releases', () => {
  assert.equal(money.paymentCaption({ status: 'held' }, 'customer'), 'Held in protection — released when the work is approved');
  assert.equal(money.paymentCaption({ status: 'held' }, 'worker'), 'Held in protection — yours when the work is approved');
  assert.equal(money.PAYMENT_HELD_NOT_INSURANCE, 'Your payment is held until the work is approved. It is not insurance.');
});

test('P8-16: the Review & Tip receipt names a Brazos decision, not the customer’s approval', () => {
  const released = expr(
    once('screens/ReviewAndTipScreen.tsx', /\{released \? (payment\.release_reason === 'auto_approved' \? 'Released automatically\.' : .*?'Released on your approval\.') :/),
    ['payment']
  );
  assert.equal(released({ release_reason: 'dispute_resolved' }), 'Released by a Brazos decision.');
  assert.equal(released({ release_reason: 'approved' }), 'Released on your approval.');
  assert.equal(released({ release_reason: 'auto_approved' }), 'Released automatically.');
});

// ---------------------------------------------------------------------------
// P8-18: a customer refunded after a dispute can still review.
// ---------------------------------------------------------------------------
test('P8-18: a refunded job payment opens the review, offers no tip it cannot take, and the job page offers the review', () => {
  const gate = expr(once('screens/ReviewAndTipScreen.tsx', /const gateState = (.*?); const amountControls/),
    ['missing', 'goBackOrHome', 'isOwner', 'job', 'loaded', 'loadError', 'load', 'payment', 'released', 'releaseRequested', 'isRefundFailureRecorded', 'navigation', 'isHeld']);
  const gateFor = (payment) =>
    gate(false, () => {}, true, { status: 'completed' }, true, null, () => {}, payment, rules.isReleased(payment), rules.isReleaseRequested(payment), () => false, {}, rules.isHeld);
  assert.equal(gateFor({ status: 'refunded' }), null, 'refunded after a dispute: the review opens');
  assert.equal(gateFor({ status: 'partially_refunded' }), null);
  assert.equal(gateFor({ status: 'held' }).title, 'Approve the work first', 'the control: held and not approved');

  const tipView = expr(once('screens/ReviewAndTipScreen.tsx', /const tipView = (.*?);/),
    ['tipDone', 'tip', 'paymentsMode', 'stripe', 'paymentsEnabled', 'payment', 'released', 'stripeReady', 'tipPhase']);
  assert.equal(tipView(false, null, 'stripe', true, true, { status: 'refunded' }, false, () => true, 'idle'), 'refunded');
  assert.equal(tipView(false, null, 'stripe', true, true, { status: 'held' }, false, () => true, 'idle'), 'notReleased', 'the control');
  assert.match(flat('screens/ReviewAndTipScreen.tsx'), /tipView === 'refunded' \? \( <Text style=\{styles\.cardNote\}>A tip can’t be added to a refunded job payment\.<\/Text>/);

  // No approval sentence under a refunded payment.
  const noted = expr(once('screens/ReviewAndTipScreen.tsx', /\{(released \|\| releaseRequested) \? \( <Text style=\{styles\.cardNote\}>/), ['released', 'releaseRequested']);
  assert.equal(noted(false, false), false);

  const offered = expr(once('screens/ClientJobDetailScreen.tsx', /case 'completed': return (payment && .*?) \? \{ label:/), ['payment', 'isReleased', 'releaseRequested']);
  assert.ok(offered({ status: 'refunded' }, rules.isReleased, false), 'the job page offers the review');
  assert.ok(offered({ status: 'partially_refunded' }, rules.isReleased, false));
  assert.ok(!offered({ status: 'unfunded' }, rules.isReleased, false), 'the control: no review off an unfunded row');
});

// ---------------------------------------------------------------------------
// P8-19: an unreadable card list is not "No Card Saved".
// ---------------------------------------------------------------------------
test('P8-19: a card list that cannot be read is an error, never an empty list', async () => {
  let answer = null;
  const cards = await loadModule('lib/paymentMethods.ts', {
    './supabase': { supabase: { functions: { invoke: async () => answer } } },
    './errorMessage': { userMessage: (m, fallback) => m ?? fallback },
  });
  for (const unreadable of [null, {}, { cards: 'none' }, { cards: [{ brand: 'visa' }] }, { cards: [{ id: 'pm_a', brand: 'visa', last4: '4242' }, null] }]) {
    answer = { data: unreadable, error: null };
    const listed = await cards.listSavedCards();
    assert.ok(listed.error, `unreadable ${JSON.stringify(unreadable)}: an error`);
    assert.equal(listed.error.message, 'Could not reach your cards right now.');
  }
  answer = { data: { cards: [] }, error: null };
  assert.deepEqual(await cards.listSavedCards(), { data: [], error: null }, 'the control: a read empty list');
});

// ---------------------------------------------------------------------------
// P8-07: the tip dialog names this visit's own tip, never another phone's.
// ---------------------------------------------------------------------------
test('P8-07: when the tip row read back is another visit’s, no dialog opens', async () => {
  const code = src('screens/ReviewAndTipScreen.tsx');
  const start = code.indexOf('  async function startCardTip() {');
  const end = code.indexOf('\n  /** Step two', start);
  assert.ok(start > 0 && end > start, 'startCardTip');
  const NAMES = ['tipValid', 'tipCents', 'sendingTipRef', 'setSendingTip', 'paymentProvider', 'job', 'alertAsync', 'userMessage',
    'load', 'fetchJobTip', 'activeRef', 'setTip', 'earlierTipNotice', 'formatBudget', 'confirmCardTip', 'tipSessionRef',
    'setTipPhase', 'setConfirmTip'];
  const build = new Function(...NAMES, `${code.slice(start, end)}\nreturn startCardTip;`);
  const run = async (rowId) => {
    const log = [];
    const tipSessionRef = { current: null };
    const startCardTip = build(true, 500, { current: false }, () => {},
      { beginTipCheckout: async () => ({ data: { paymentId: 't1', clientSecret: 's', customerId: 'c', ephemeralKeySecret: 'e' }, error: null }) },
      { id: 'j1' }, async (title, body) => log.push(title, body), (e, fallback) => e?.message ?? fallback,
      async () => log.push('reload'), async () => ({ data: { id: rowId, status: 'unfunded', amount_cents: 1000, charge_amount_cents: 1060 }, error: null }),
      { current: true }, () => log.push('set tip'), () => null, (c) => `$${c / 100}`, async () => log.push('poll'), tipSessionRef,
      () => {}, (v) => log.push(`dialog ${v}`));
    await startCardTip();
    return { log, session: tipSessionRef.current };
  };
  const other = await run('t2');
  assert.ok(!other.log.includes('dialog true'), 'another visit’s row opens no dialog');
  assert.deepEqual(other.log, ['Could not start the tip', 'Another tip was started for this job. Check the amount and try again.', 'reload']);
  assert.equal(other.session, null);
  const own = await run('t1');
  assert.deepEqual(own.log, ['set tip', 'dialog true'], 'the control: its own row');
});

// ---------------------------------------------------------------------------
// P4-12 (= P9-13): the deletion screen promises only what the Privacy Policy says.
// ---------------------------------------------------------------------------
test('P4-12: the payment-records line follows the approved Privacy Policy', async () => {
  const { PRIVACY_POLICY } = await loadModule('lib/legal/privacyPolicy.ts', { '../appLinks': { SUPPORT_EMAIL: 'support@example.test' } });
  const policy = PRIVACY_POLICY.replace(/\s+/g, ' ');
  const kept = [...flat('screens/DeleteAccountScreen.tsx').matchAll(/<Line text="([^"]*)" \/>/g)].map((m) => m[1]);
  const line = kept.find((t) => /^Payment records/.test(t));
  assert.ok(line, 'the payment-records line');
  assert.doesNotMatch(line, /no longer identify/, 'the policy does not promise it');
  assert.doesNotMatch(policy, /no longer identify/);
  assert.match(policy, /payment records may be retained, shown under "Deleted user", so other users' job records stay intact and for dispute or legal needs\./);
  assert.equal(line, 'Payment records are kept, shown under “Deleted user”, for dispute and legal needs.');
});

// ---------------------------------------------------------------------------
// A2 follow-up 1 (P8-07): the tip status check reads this attempt by its payment id.
// ---------------------------------------------------------------------------
test('P8-07: the tip poll and the re-check report this attempt, never another phone’s tip', async () => {
  const code = src('screens/ReviewAndTipScreen.tsx');
  const slice = (from, to) => {
    const start = code.indexOf(from);
    const end = code.indexOf(to, start);
    assert.ok(start > 0 && end > start, from);
    return stripTypeScriptTypes(code.slice(start, end), { mode: 'strip' });
  };
  const NAMES = ['setTipPhase', 'activeRef', 'CHECKOUT_POLL_TIMEOUT_MS', 'CHECKOUT_POLL_INTERVAL_MS', 'fetchJobTip', 'fetchTipById', 'job',
    'classifyTipPoll', 'setTip', 'isTipConfirmed', 'setTipChoice', 'setCustomTip', 'sleep', 'tipAttemptRef'];
  const { classifyTipPoll } = await loadModule('lib/payments.ts', {
    './supabase': { supabase: null }, './jobs': { formatBudget: () => '' }, './paymentRules': rules,
  });
  const run = (fnSource, name, attempt) => {
    const log = [];
    const fn = new Function(...NAMES, `${fnSource}\nreturn ${name};`)(
      (p) => log.push(`phase ${p}`), { current: true }, 1000, 0,
      async () => ({ data: { id: 't2', status: 'held' }, error: null }), // the other phone's tip, the job's newest
      async (id) => ({ data: id === 't1' ? { id: 't1', status: 'voided' } : null, error: null }), // this attempt: replaced
      { id: 'j1' }, classifyTipPoll, (row) => log.push(`tip ${row?.id ?? null}`),
      (o) => o === 'charged' || o === 'released', () => {}, () => {}, async () => {}, attempt);
    return { fn, log };
  };
  const poll = run(slice('  async function confirmCardTip(', '\n  /** The third branch'), 'confirmCardTip', { current: null });
  await poll.fn('t1');
  assert.deepEqual(poll.log, ['phase confirming', 'tip t1', 'tip null', 'phase gone'], 'the poll: this attempt was replaced, so it did not go through');
  const recheck = run(slice('  async function recheckTip()', '\n  // A2 (P8-18)'), 'recheckTip', { current: 't1' });
  await recheck.fn();
  assert.deepEqual(recheck.log, ['tip t1', 'tip null', 'phase gone'], 'the re-check: the same attempt');
});

// ---------------------------------------------------------------------------
// A2 follow-up 2 (P8-16): a release from a dispute decision is never the customer's approval.
// ---------------------------------------------------------------------------
const DISPUTE = { release_reason: 'dispute_resolved' };
const CUSTOMER_APPROVAL = /You approved|say-so|your approval|approved the finished work/;

test('P8-16: Approve or Dispute names a Brazos decision, not the customer’s approval', () => {
  const note = expr(once('screens/ApproveOrDisputeScreen.tsx', /<Text style=\{styles\.paymentNote\}> \{(released \? payment\.release_reason === 'auto_approved' .*?)\} <\/Text> \)\}/),
    ['released', 'releaseRequested', 'isPayoutOnItsWay', 'payment', 'releaseAllowed']);
  const onWay = () => true;
  const notOnWay = () => false;
  assert.equal(note(true, false, notOnWay, DISPUTE, true), 'Released to the worker by a Brazos decision.');
  assert.equal(note(false, true, notOnWay, DISPUTE, true), 'Approved by a Brazos decision.');
  assert.equal(note(false, true, onWay, DISPUTE, true), 'Approved by a Brazos decision. The payment is on its way to the worker and shows as released when the transfer lands.');
  assert.equal(note(true, false, notOnWay, { release_reason: 'approved' }, true), 'You approved the work and the payment was released to the worker.', 'the control');
});

test('P8-16: the worker’s job page names a Brazos decision, not the customer’s approval', () => {
  const code = src('screens/WorkerJobScreen.tsx');
  const start = code.indexOf("return 'This job was cancelled. Nothing is held for it.';");
  const from = code.indexOf('}', start) + 1;
  const end = code.indexOf("if (lifecycle === 'awaiting_approval')", from);
  assert.ok(start > 0 && end > from, 'the sentences after the cancelled branch');
  const NAMES = ['payment', 'clientName', 'isReleased', 'lifecycle', 'isRefundFailureRecorded', 'isReleaseRequested', 'isRefundQueued',
    'isCancellationFeeKept', 'isPayoutOnItsWay', 'waitingOnSetup', 'PAYOUT_SETUP_NOTICE'];
  const line = new Function(...NAMES, `${code.slice(from, end)}\nreturn undefined;`);
  const say = (payment, onWay, setup = false) =>
    line(payment, 'Casey', rules.isReleased, 'completed', () => false, rules.isReleaseRequested, rules.isRefundQueued,
      rules.isCancellationFeeKept, () => onWay, setup, 'An approved payment is waiting on your payout setup before it can be sent to you.');
  const released = say({ ...DISPUTE, status: 'released' }, false);
  const onItsWay = say({ ...DISPUTE, status: 'held', release_requested_at: 'x' }, true);
  const setup = say({ ...DISPUTE, status: 'held', release_requested_at: 'x' }, true, true);
  const approved = say({ ...DISPUTE, status: 'held', release_requested_at: 'x' }, false);
  for (const s of [released, onItsWay, setup, approved]) assert.doesNotMatch(s, CUSTOMER_APPROVAL, s);
  assert.equal(released, 'Brazos decided the report and the payment was released.');
  assert.equal(approved, 'Brazos decided the report.');
  assert.equal(say({ release_reason: 'approved', status: 'released' }, false), 'Casey approved the finished work and the payment was released.', 'the control');
});

test('P8-16: Review & Tip’s approved lines name a Brazos decision, not the customer’s say-so', () => {
  const note = expr(once('screens/ReviewAndTipScreen.tsx', /\{released \|\| releaseRequested \? \( <Text style=\{styles\.cardNote\}> \{(.*?)\} <\/Text> \) : null\}/),
    ['released', 'isPayoutOnItsWay', 'payment']);
  assert.equal(note(false, () => false, DISPUTE), 'Approved by a Brazos decision.');
  assert.equal(note(false, () => true, DISPUTE), 'Approved by a Brazos decision. The payment is on its way to the worker and shows as released when the transfer lands.');
  assert.equal(note(false, () => false, { release_reason: 'approved' }), 'Approved on your say-so.', 'the control');
});

// ---------------------------------------------------------------------------
// A2 follow-up 4 (P8-16): the same true words before the hire and on the website.
// ---------------------------------------------------------------------------
test('P8-16: the accept confirm, the home explainer and the website say "approved", not "you approve"', async () => {
  const { acceptOfferConfirmMessage } = await loadModule('lib/offerCopy.ts', {
    './time': { formatShortDay: () => '' }, './moneyCopy': money,
  });
  const message = acceptOfferConfirmMessage({ quote: { priceLabel: '$120', feeLabel: '$9', totalLabel: '$129' }, savedCardLabel: 'Visa ···· 4242' });
  assert.match(message, /Visa ···· 4242 is charged the total now, and the funds are held in protection until the work is approved\./);
  assert.doesNotMatch(flat('components/HowBrazosWorks.tsx'), /after you approve/);
  assert.match(flat('components/HowBrazosWorks.tsx'), /The worker gets it only after the job is approved\./);

  const { spawnSync } = await import('node:child_process');
  const { mkdtempSync, readFileSync, rmSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const out = mkdtempSync(join(tmpdir(), 'brazos-a2-site-'));
  try {
    const built = spawnSync(process.execPath, ['scripts/build-site.mjs', '--out', out], { cwd: root, encoding: 'utf8' });
    assert.equal(built.status, 0, built.stderr);
    const support = readFileSync(join(out, 'support.html'), 'utf8');
    assert.doesNotMatch(support, /until you approve/);
    assert.match(support, /Your payment is held until the finished work is approved\. It is not insurance\./);
  } finally {
    rmSync(out, { recursive: true, force: true });
  }
});
