// Pack 1, F2: a refund the provider reports as failed is not money that reached the customer.
// The database side is proven in supabase/tests/426_refund_failed.sql; this file executes the two
// pure parts the app and the drain read (the caption table, the predicate, the drain's verdict on a
// refund answered 2xx with status failed or canceled) and pins the wiring as text: the webhook
// subscribes refund.failed, MoneyText passes the fact through, and both customer cards read it.
// Codex round 3 (direction A): the status no longer moves on a failure, so the fact is
// refund_failed_at itself, on a held, refunded or partially_refunded row alike (R3-A8).
// Codex round 4 (R4-A5): refund_failed_at alone, whatever refund_cents says; the customer's failure
// sentence comes before every tip and status sentence, on every customer card. P3: after the owner
// records the arrangement (refund_arranged_at), the customer reads that it was refunded another way.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

import { settlementVerdict } from '../supabase/functions/process-settlements/classify.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (path) => readFileSync(join(root, path), 'utf8');
const strip = (s) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '');
const code = (path) => strip(read(path)).replace(/\s+/g, ' ');

const { paymentCaption } = await import(pathToFileURL(join(root, 'lib/moneyCopy.ts')).href);
const { isPayoutOnItsWay, isRefundArranged, isRefundFailed } = await import(pathToFileURL(join(root, 'lib/paymentRules.ts')).href);

const FAILED_CAPTION = 'Refund didn’t go through — Brazos will arrange it';
const ARRANGED_CAPTION = 'Refunded another way';
const ARRANGED_NOTE = 'The refund to your card didn’t go through, so Brazos refunded you another way.';

test('F2 · the drain: a refund answered 2xx with status failed or canceled stops; any other status is sent', () => {
  for (const status of ['failed', 'canceled']) {
    const v = settlementVerdict('refund', { status: 200, body: { id: 're_1', object: 'refund', amount: 750, status } });
    assert.equal(v.result, 'refused', `${status}: refused`);
    assert.equal(v.next, 'stop', `${status}: the row stops and shows in payment_attention`);
    assert.equal(v.ref, null, `${status}: no refund is written back as sent`);
    assert.match(v.message, new RegExp(`re_1 ${status}`), `${status}: the message names the refund and its status`);
  }
  for (const status of ['pending', 'succeeded', 'requires_action', undefined]) {
    const v = settlementVerdict('refund', { status: 200, body: { id: 're_2', object: 'refund', amount: 750, status } });
    assert.equal(v.result, 'sent', `${String(status)}: sent (control)`);
    assert.equal(v.ref, 're_2');
  }
  // A transfer has no refund status: unchanged.
  const t = settlementVerdict('transfer', { status: 200, body: { id: 'tr_1', amount: 750, status: 'failed' } });
  assert.equal(t.result, 'sent', 'a transfer is read as before (control)');
});

test('F2 · the predicate: a refund the provider failed, whatever the status it left', () => {
  const held = { status: 'held', refund_cents: 5375 };
  assert.equal(isRefundFailed({ ...held, refund_failed_at: '2026-11-15T10:00:00Z' }), true);
  assert.equal(isRefundFailed({ ...held, refund_failed_at: null }), false, 'no failure recorded');
  assert.equal(isRefundFailed(held), false, 'an older row without the column');
  // R3: the status stays refunded or partially_refunded after a failure; refund_failed_at clears
  // only when the owner records the arrangement (resolve_refund_failure).
  for (const status of ['refunded', 'partially_refunded']) {
    assert.equal(isRefundFailed({ status, refund_cents: 5375, refund_failed_at: '2026-11-15T10:00:00Z' }), true,
      `${status}: the failure still shows`);
    assert.equal(isRefundFailed({ status, refund_cents: 5375, refund_failed_at: null }), false, `${status}: the arrangement recorded`);
  }
  // R4-A5: a failure whose charge.refunded never came can leave refund_cents empty; it still shows.
  assert.equal(isRefundFailed({ status: 'held', refund_cents: 0, refund_failed_at: '2026-11-15T10:00:00Z' }), true,
    'no refund queued by the app: the failure still shows');
  assert.equal(isRefundFailed({ status: 'released', refund_failed_at: '2026-11-15T10:00:00Z' }), true, 'refund_cents absent');
});

test('P3 · the predicate: arranged only while no failure waits', () => {
  const at = '2026-11-15T10:00:00Z';
  assert.equal(isRefundArranged({ refund_failed_at: null, refund_arranged_at: at }), true, 'the owner recorded the arrangement');
  assert.equal(isRefundArranged({ refund_failed_at: at, refund_arranged_at: at }), false, 'a new failure since: failed wins');
  assert.equal(isRefundArranged({ refund_failed_at: null, refund_arranged_at: null }), false, 'nothing arranged');
  assert.equal(isRefundArranged({}), false, 'an older row without the columns');
  assert.equal(isRefundFailed({ refund_failed_at: at, refund_arranged_at: at }), true, 'and the failure shows again');
});

test('F2 · the caption: the customer is never told the money is on its way to their card after a failure', () => {
  assert.equal(paymentCaption({ status: 'held', refundQueued: true, refundFailed: true }, 'customer'), FAILED_CAPTION);
  assert.equal(
    paymentCaption({ status: 'held', refundQueued: true, feeKept: true, refundFailed: true, counterpartFirstName: 'Sam' }, 'customer'),
    FAILED_CAPTION,
    'the fee variant too'
  );
  // The worker's own money is not touched by the customer's refund: their fee sentence stays. Codex R7-A3:
  // the worker is not told that a refund which failed is on its way to the customer (no caption).
  // Codex R8-A1: the fee sentence under the database's fact, and none without it. R10: a fee whose
  // refund failed waits for a person (460 F6); the fact stays only for a transfer already begun.
  assert.equal(paymentCaption({ status: 'held', refundQueued: true, refundFailed: true }, 'worker'), null);
  assert.equal(paymentCaption({ status: 'held', refundQueued: true, feeKept: true, refundFailed: true, payoutOnItsWay: true }, 'worker'), 'Cancellation fee — on its way to you');
  assert.equal(paymentCaption({ status: 'held', refundQueued: true, feeKept: true, refundFailed: true }, 'worker'), null);
  // R3-A8: a refunded or partially_refunded row whose refund failed is never "Refunded" to the customer.
  assert.equal(paymentCaption({ status: 'refunded', refundFailed: true }, 'customer'), FAILED_CAPTION);
  assert.equal(paymentCaption({ status: 'partially_refunded', refundFailed: true }, 'customer'), FAILED_CAPTION);
  assert.equal(paymentCaption({ status: 'refunded', refundFailed: true }, 'worker'), 'Refunded to the customer');
  // Controls: no failure, the sentences as before; the status speaks for every other state.
  assert.equal(paymentCaption({ status: 'held', refundQueued: true }, 'customer'), 'Refund on its way — back on your card in a few days');
  assert.equal(paymentCaption({ status: 'refunded' }, 'customer'), 'Refunded');
  assert.equal(paymentCaption({ status: 'partially_refunded' }, 'customer'), 'Partly refunded');
  // R4-A5: no status condition: a released or voided row whose refund failed says so too.
  assert.equal(paymentCaption({ status: 'released', refundFailed: true }, 'customer'), FAILED_CAPTION);
  assert.equal(paymentCaption({ status: 'voided', refundFailed: true }, 'customer'), FAILED_CAPTION);
  assert.equal(paymentCaption({ status: 'released' }, 'customer'), 'Paid', 'control: no failure');
  // R4-A5: a tip: the failure comes before the tip sentences; the worker's tip sentences stay.
  for (const status of ['held', 'released', 'refunded']) {
    assert.equal(paymentCaption({ status, tip: true, refundFailed: true, counterpartFirstName: 'Sam' }, 'customer'), FAILED_CAPTION,
      `a ${status} tip`);
  }
  // Codex R8-A1: the worker's tip sentence under the database's fact (a failed refund of part of the
  // tip leaves the transfer due, as 460 row 13a), and none without it.
  assert.equal(paymentCaption({ status: 'held', tip: true, refundFailed: true, payoutOnItsWay: true, counterpartFirstName: 'Ann' }, 'worker'), 'Tip from Ann — on its way');
  assert.equal(paymentCaption({ status: 'held', tip: true, refundFailed: true, counterpartFirstName: 'Ann' }, 'worker'), null);
  assert.equal(paymentCaption({ status: 'held', tip: true, payoutOnItsWay: true, counterpartFirstName: 'Sam' }, 'customer'), 'Tip on its way to Sam', 'control');
});

test('P3 · the caption: refunded another way, for the customer only; a new failure wins', () => {
  for (const status of ['held', 'refunded', 'partially_refunded', 'released', 'voided']) {
    assert.equal(paymentCaption({ status, refundArranged: true }, 'customer'), ARRANGED_CAPTION, `${status}: the customer`);
    assert.equal(paymentCaption({ status, refundFailed: true }, 'customer'), FAILED_CAPTION, `${status}: the failure`);
    const worker = paymentCaption({ status, refundArranged: true }, 'worker');
    // Codex R11-A2: on a held row never approved, approval sends the worker nothing: the first words alone.
    const own = status === 'held' ? 'Held in protection' : paymentCaption({ status }, 'worker');
    assert.equal(worker, own, `${status}: the worker reads their own sentence`);
    assert.notEqual(worker, ARRANGED_CAPTION);
    assert.notEqual(paymentCaption({ status, refundFailed: true }, 'worker'), FAILED_CAPTION, `${status}: the worker never reads the failure`);
  }
  assert.equal(paymentCaption({ status: 'held', tip: true, refundArranged: true, counterpartFirstName: 'Sam' }, 'customer'), ARRANGED_CAPTION,
    'a tip too, before its tip sentence');
  assert.equal(paymentCaption({ status: 'held', refundQueued: true, feeKept: true, refundArranged: true }, 'customer'), ARRANGED_CAPTION,
    'before the cancellation sentences');
  assert.equal(paymentCaption({ status: 'refunded', refundFailed: true, refundArranged: true }, 'customer'), FAILED_CAPTION, 'failed wins');
});

test('F2 · [static] the webhook subscribes refund.failed; MoneyText and the cancelled-job card carry the fact', () => {
  const webhook = read('supabase/functions/stripe-webhook/index.ts');
  const handled = [...webhook.match(/HANDLED_EVENTS = new Set\(\[([\s\S]*?)\]\)/)[1].matchAll(/'([^']+)'/g)].map((m) => m[1]);
  assert.ok(handled.includes('refund.failed'), 'refund.failed is subscribed');

  const money = code('ui/primitives/MoneyText.tsx');
  // Codex R8-A1: the fee's sent fact and the payout fact ride beside feeKept.
  assert.match(money, /waitingOnPayoutSetup, refundFailed, refundArranged, refundQueued, feeKept, feeSent, payoutOnItsWay, tip, counterpartFirstName \}, perspective/);

  const detail = code('screens/ClientJobDetailScreen.tsx');
  // R3-A8: the main payment card (a job that is not cancelled, a refund resolved for the customer)
  // passes both refund facts too.
  const main = detail.slice(detail.lastIndexOf('<MoneyText', detail.indexOf('releaseRequested={releaseRequested}')));
  const card = main.slice(0, main.indexOf('/>'));
  assert.match(card, /refundQueued=\{isRefundQueued\(payment\)\}/, 'the main card passes the queued refund');
  assert.match(card, /refundFailed=\{isRefundFailed\(payment\)\}/, 'the main card passes the failure');
  // R5-A4: the note is a function of the row, so a failed or voided row's refund reads the same sentences.
  assert.match(detail, /const cancelledMoneyNote = moneyNoteFor\(cancelledPayment\);/);
  const note = detail.slice(detail.indexOf('const moneyNoteFor = (row: Payment | null) => {'));
  const failedAt = note.indexOf('if (isRefundFailed(row))');
  assert.ok(failedAt > -1 && failedAt < note.indexOf('if (isCancellationFeeKept(row))'), 'the failure is asked first');
  assert.match(note, /The cancellation fee goes to \$\{workerFirstName\}\. The refund of the rest to your card didn’t go through; Brazos will arrange it another way\./);
  assert.match(note, /'The refund to your card didn’t go through\. Brazos will arrange it another way\.'/);
  assert.match(read('lib/payments.ts'), /refund_failed_at\?: string \| null;/, 'the Payment type carries the column');
  // P3: the arranged sentence comes right after the failure, before every other refund sentence.
  const arrangedAt = note.indexOf('if (isRefundArranged(row))');
  assert.ok(arrangedAt > failedAt && arrangedAt < note.indexOf('if (isCancellationFeeKept(row))'), 'arranged is asked second');
  assert.ok(note.slice(arrangedAt, note.indexOf('if (isCancellationFeeKept(row))')).includes(`'${ARRANGED_NOTE}'`),
    'the arranged note, word for word');
});

test('R4-A5, P3 · [static] every customer card passes both facts; the worker card passes neither; the columns are read', () => {
  // Each customer MoneyText: the element from "<MoneyText" to its "/>".
  const cards = (path) => {
    const src = code(path);
    const out = [];
    for (let i = src.indexOf('<MoneyText'); i > -1; i = src.indexOf('<MoneyText', i + 1)) out.push(src.slice(i, src.indexOf('/>', i)));
    return out;
  };
  // The row each card shows, in order, read off its cents. R5-A4: the cancelled card shows
  // cancelledPayment (the active row, else a failed or voided row with a refund issue); the tip
  // screen also shows a replaced tip (tipIssue).
  const customer = {
    'screens/ClientJobDetailScreen.tsx': ['cancelledPayment', 'payment', 'payment', 'payment'],
    'screens/ApproveOrDisputeScreen.tsx': ['payment'],
    'screens/CheckoutScreen.tsx': ['payment'],
    'screens/JobConfirmedScreen.tsx': ['payment'],
    'screens/ReviewAndTipScreen.tsx': ['payment', 'tipIssue', 'tip'],
  };
  for (const [path, rows] of Object.entries(customer)) {
    const found = cards(path);
    assert.equal(found.length, rows.length, `${path}: ${rows.length} MoneyText`);
    for (const [i, card] of found.entries()) {
      const shown = card.match(/^<MoneyText cents=\{(?:customerChargeCents\((\w+)\)|(\w+)\.amount_cents)\} state=\{(\w+)\.status\}/);
      assert.ok(shown, `${path}: card ${i + 1} names its row`);
      const row = shown[1] ?? shown[2];
      assert.equal(row, rows[i], `${path}: card ${i + 1} shows ${rows[i]}`);
      assert.equal(shown[3], row, `${path}: card ${i + 1} reads cents and state off one row`);
      assert.ok(card.includes(`refundFailed={isRefundFailed(${row})}`), `${path}: a card passes refundFailed (${row})`);
      assert.ok(card.includes(`refundArranged={isRefundArranged(${row})}`), `${path}: a card passes refundArranged (${row})`);
    }
  }
  // Codex R7-A3: the worker's job card passes both facts, so it promises no payout beside a failed or
  // arranged refund (tests/payoutPromise.test.mjs); paymentCaption never gives the worker the customer's
  // sentences (P3 above). The Earnings figure shows no caption and carries neither.
  // A2-M5 4d-1: before it, the held payment of a cancelled job held for review, which (as the Earnings
  // figure) shows no caption and carries neither.
  const workerCards = cards('screens/WorkerJobScreen.tsx');
  assert.equal(workerCards.length, 2, 'the held-for-review figure and the worker job card are found');
  assert.ok(workerCards[0].startsWith('<MoneyText cents={payment.charge_amount_cents} state={payment.status} captionHidden ') && !/refundFailed|refundArranged/.test(workerCards[0]),
    'the held-for-review figure shows no caption');
  assert.ok(workerCards[1].includes('refundFailed={isRefundFailed(payment)}') && workerCards[1].includes('refundArranged={isRefundArranged(payment)}'),
    'the worker job card passes both facts');
  const earningsCards = cards('screens/EarningsScreen.tsx');
  assert.ok(earningsCards.length >= 1, 'the Earnings figure is found');
  for (const card of earningsCards) {
    assert.ok(card.includes('captionHidden') && !/refundFailed|refundArranged/.test(card), 'the Earnings figure shows no caption');
  }
  const columns = read('lib/payments.ts').match(/const PAYMENT_COLUMNS =\s*'([^']+)'/)[1].split(', ');
  assert.ok(columns.includes('refund_failed_at') && columns.includes('refund_arranged_at'), 'PAYMENT_COLUMNS reads both columns');
  // The tip note never says the tip is on its way, or went, to the worker once its refund failed or was arranged.
  const review = code('screens/ReviewAndTipScreen.tsx');
  const tipNote = review.slice(review.indexOf('const tipDoneNote = (() => {'));
  assert.match(tipNote, /^const tipDoneNote = \(\(\) => \{ if \(!tip\) return null; const where = isRefundFailed\(tip\) \|\| isRefundArranged\(tip\) \? null : isPayoutOnItsWay\(tip\)/);
});

test('R5-A4, R6-A2 · [static] a failed or arranged refund on a failed or voided row reaches the customer', async () => {
  // The read: the same table, RLS and columns as the active-row reads; one row. Codex R6-A2: a
  // failure still open (refund_failed_at set) before arranged history, then the newest, so an older
  // open failure beside a newer arranged row is the one shown (rows: 426 I3, I4).
  const lib = code('lib/payments.ts');
  assert.match(
    lib,
    /export async function fetchJobRefundIssue\(jobId: string, kind: 'job_payment' \| 'tip' = 'job_payment'\) \{ const \{ data, error \} = await supabase \.from\('payments'\) \.select\(PAYMENT_COLUMNS\) \.eq\('job_id', jobId\) \.eq\('kind', kind\) \.in\('status', \['failed', 'voided'\]\) \.or\('refund_failed_at\.not\.is\.null,refund_arranged_at\.not\.is\.null'\) \.order\('refund_failed_at', \{ ascending: false, nullsFirst: false \}\) \.order\('created_at', \{ ascending: false \}\) \.limit\(1\) \.maybeSingle\(\); return \{ data: data \? \{ \.\.\.\(data as PaymentColumns\), payoutOnItsWay: false \} : null, error \}; \}/
  );
  // Codex R8-A1: a failed or voided row is never on its way: the read writes the fact false in plain sight.
  // Executed: the installed client sends those two orders in that sequence, open failures first
  // (desc, nulls last); no request is made.
  const { createClient } = await import('@supabase/supabase-js');
  const offline = createClient('http://127.0.0.1:1', 'offline', { auth: { persistSession: false, autoRefreshToken: false } });
  const query = offline.from('payments').select('id')
    .order('refund_failed_at', { ascending: false, nullsFirst: false })
    .order('created_at', { ascending: false })
    .limit(1);
  assert.equal(query.url.searchParams.get('order'), 'refund_failed_at.desc.nullslast,created_at.desc');
  // Control: the active-row reads keep their filter, so checkout and the tip flow still see one live row.
  for (const name of ['fetchJobPayment', 'fetchJobTip']) {
    const body = lib.slice(lib.indexOf(`export async function ${name}(`), lib.indexOf('export ', lib.indexOf(`export async function ${name}(`) + 1));
    assert.ok(body.includes(".not('status', 'in', '(failed,voided)')"), `${name} still reads the active row only`);
  }

  // The job page: read beside the payment; a failed read is a failed status read; cleared on a new job.
  const detail = code('screens/ClientJobDetailScreen.tsx');
  assert.match(detail, /Promise\.all\(\[fetchJobPaymentState\(job\.id\), fetchOpenJobDispute\(job\.id\), fetchJobRefundIssue\(job\.id\)\]\)\.then\( \(\[paymentResult, disputeResult, issueResult\]\) => \{/);
  assert.match(detail, /if \(!issueResult\.error\) setRefundIssue\(issueResult\.data\);/);
  assert.match(detail, /if \(!paymentResult\.error && !disputeResult\.error && !issueResult\.error\) setPaymentRead\(true\);/);
  assert.match(detail, /setStatusReadError\(!!\(paymentResult\.error \|\| disputeResult\.error \|\| issueResult\.error\)\);/);
  assert.match(detail, /setRefundIssue\(null\); setOpenDispute\(null\); setStatusReadError\(false\); setPaymentRead\(false\); \}, \[job\.id\]\);/);
  // The cancelled job: the row shown, and the sentence. No new sentence: "No further action is needed." is dropped.
  assert.match(detail, /const cancelledPayment = payment \?\? refundIssue;/);
  assert.match(detail, /\{payment \? 'The job remains here for your records; what happened to the payment is below\.' : refundIssue \? 'The job remains here for your records\.' : 'No further action is needed\. The job remains here for your records\.'\}/);
  assert.match(detail, /statusReadBanner \) : cancelledPayment \? \( <Card /);
  // Beside a replacement active row, in the same sentences: on the cancelled card, and under the live payment card.
  assert.equal((detail.match(/<Text style=\{styles\.paymentNote\}>\{moneyNoteFor\(refundIssue\)\}<\/Text>/g) ?? []).length, 2);
  assert.match(detail, /\{payment && refundIssue \? <Text style=\{styles\.paymentNote\}>\{moneyNoteFor\(refundIssue\)\}<\/Text> : null\} <\/Card> \) : null\}/);
  assert.match(detail, /\{refundIssue \? <Text style=\{styles\.paymentNote\}>\{moneyNoteFor\(refundIssue\)\}<\/Text> : null\} \{\} \{\(hasBefore \|\| hasCompletionEvidence\)/);

  // The tip screen: a replaced tip, read beside the live one; a failed read is a load error.
  const review = code('screens/ReviewAndTipScreen.tsx');
  assert.match(review, /await Promise\.all\(\[ fetchJobPaymentState\(job\.id\), fetchJobTip\(job\.id\), fetchJobRefundIssue\(job\.id, 'tip'\), \]\);/);
  assert.match(review, /if \(tipIssueRes\.error\) \{ const message = userMessage\(tipIssueRes\.error\); setLoadError\(\(prev\) => prev \?\? message\); \} else setTipIssue\(tipIssueRes\.data\);/);
  assert.match(review, /\{tipIssue \? \( <MoneyText cents=\{tipIssue\.amount_cents\} state=\{tipIssue\.status\} tip refundFailed=\{isRefundFailed\(tipIssue\)\} refundArranged=\{isRefundArranged\(tipIssue\)\} counterpartFirstName=\{firstNameOf\(workerName\)\} \/> \) : null\}/);
});

test('R5-A5, R7-A3 · [static] no "on its way to the worker" beside a refund (queued, failed or arranged); the approval sentences stay', () => {
  const ON_ITS_WAY = ' The payment is on its way to the worker and shows as released when the transfer lands.';
  const detail = code('screens/ClientJobDetailScreen.tsx');
  assert.match(detail, /\{stripe && isPayoutOnItsWay\(payment\) \? \( <Text style=\{styles\.paymentNote\}> The payment reaches/);
  assert.equal((detail.match(/The payment reaches \{workerFirstName\} once their payout account is ready/g) ?? []).length, 1, 'one note, behind the guard');

  // The refund branch comes before the approval sentences; a comment may sit after "?".
  const approve = code('screens/ApproveOrDisputeScreen.tsx').match(
    /releaseRequested && !isPayoutOnItsWay\(payment\) \? (?:\/\/[^']*)?payment\.release_reason === 'auto_approved' \? '([^']*)' : payment\.release_reason === 'dispute_resolved' \? '([^']*)' : '([^']*)' : releaseRequested \? payment\.release_reason === 'auto_approved' \? (?:\/\/[^']*)?'([^']*)' : payment\.release_reason === 'dispute_resolved' \? '([^']*)' : '([^']*)'/
  );
  assert.ok(approve, 'ApproveOrDispute: the refund branch, then the approval sentences');
  // R7-A3: on a refund row an issue can have been reported after the timer: RT's existing first sentence.
  // Codex R8-A1: so on every row not on its way (an issue after the timer is Failure A, refund or not).
  assert.deepEqual(approve.slice(1, 4), ['Approved automatically.', 'Approved by a Brazos decision.', 'You approved the work.']);
  assert.deepEqual(approve.slice(4, 7), [
    `Approved automatically with no issue reported.${ON_ITS_WAY}`,
    `Approved by a Brazos decision.${ON_ITS_WAY}`,
    `You approved the work.${ON_ITS_WAY}`,
  ], 'control: without a refund issue the sentences are as before');

  const review = code('screens/ReviewAndTipScreen.tsx').match(
    /: !isPayoutOnItsWay\(payment\) \? (?:\/\/[^']*)?payment\.release_reason === 'auto_approved' \? '([^']*)' : payment\.release_reason === 'dispute_resolved' \? '([^']*)' : '([^']*)' : payment\.release_reason === 'auto_approved' \? '([^']*)' : payment\.release_reason === 'dispute_resolved' \? '([^']*)' : '([^']*)'/
  );
  assert.ok(review, 'ReviewAndTip: the refund branch, then the approval sentences');
  assert.deepEqual(review.slice(1, 4), ['Approved automatically.', 'Approved by a Brazos decision.', 'Approved on your say-so.']);
  assert.deepEqual(review.slice(4, 7), [
    `Approved automatically.${ON_ITS_WAY}`,
    `Approved by a Brazos decision.${ON_ITS_WAY}`,
    `Approved on your say-so.${ON_ITS_WAY}`,
  ], 'control: without a refund issue the sentences are as before');
});

test('R6-A3, R7-A3 · the tip card’s payout sentence only under the one payout rule; the first sentence stays (A10a)', () => {
  const PAYOUT = 'Yours is approved and on its way — if they haven’t set up payouts yet, it lands the moment they do.';
  const review = code('screens/ReviewAndTipScreen.tsx');
  const branch = review.match(
    /\) : tipView === 'notReleased' && payment \? \( <Text style=\{styles\.cardNote\}> A tip can be added once the job payment reaches \{workerName \?\? 'the worker'\}\. \{([^?{}]+) \? ' ([^']*)' : null\} <\/Text> \) : tipView === 'unavailable' \? \(/
  );
  assert.ok(branch, 'the notReleased branch: the first sentence always, then the payout sentence behind a guard');
  assert.equal(branch[1].trim(), 'isPayoutOnItsWay(payment)', 'the one payout rule (R7-A3)');
  assert.equal(branch[2], PAYOUT, 'the owner’s words (A10a), unchanged');
  assert.equal((review.match(/Yours is approved and on its way/g) ?? []).length, 1, 'said in this branch only');
  // Executed: the guard as written, on the rows Codex names (held, approval time set, nothing transferred).
  // Codex R8-A1: each row carries the fact as the database answers it (supabase/tests/460_payout_on_its_way.sql).
  const shown = new Function('isPayoutOnItsWay', 'payment', `return ${branch[1]};`);
  const approved = { status: 'held', release_requested_at: '2026-11-15T10:00:00Z', transfer_cents: 0, refund_cents: 5375 };
  assert.equal(shown(isPayoutOnItsWay, { ...approved, refund_failed_at: '2026-11-15T11:00:00Z', refund_arranged_at: null, payoutOnItsWay: false }), false,
    'refund failed: no payout sentence');
  assert.equal(shown(isPayoutOnItsWay, { ...approved, refund_failed_at: null, refund_arranged_at: '2026-11-15T12:00:00Z', payoutOnItsWay: false }), false,
    'refund arranged: no payout sentence');
  // Codex R7-A3: the refund directed to the customer after the approval, both refund flags null (460 row 11).
  assert.equal(shown(isPayoutOnItsWay, { ...approved, refund_failed_at: null, refund_arranged_at: null, payoutOnItsWay: false }), false,
    'refund queued, nothing failed: no payout sentence');
  // Codex R8-A1 (D6): a hand refund that failed follows the database. R10: of any part of the charge,
  // the transfer waits for a person (460 row 13a); the fact stays only for a transfer already begun.
  const handFailed = { status: 'held', release_requested_at: '2026-11-15T10:00:00Z', transfer_cents: 4975, refund_cents: 0, refund_failed_at: '2026-11-15T11:00:00Z' };
  assert.equal(shown(isPayoutOnItsWay, { ...handFailed, payoutOnItsWay: false }), false, 'a hand refund of the whole charge failed: no payout sentence');
  assert.equal(shown(isPayoutOnItsWay, { ...handFailed, payoutOnItsWay: true }), true, 'a hand refund failed after the transfer began: the sentence follows the fact (D6)');
  assert.equal(shown(isPayoutOnItsWay, { status: 'held', release_requested_at: '2026-11-15T10:00:00Z', transfer_cents: 4975, payoutOnItsWay: true }), true,
    'control: approved, no refund issue: the sentence as before');
  // Codex R8-A1: the same columns without the fact (an issue after the timer, a reversed transfer, a card dispute).
  assert.equal(shown(isPayoutOnItsWay, { status: 'held', release_requested_at: '2026-11-15T10:00:00Z', transfer_cents: 4975, payoutOnItsWay: false }), false,
    'approved, the database says not on its way: no payout sentence');
});
