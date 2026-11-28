import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

import {
  REFUND_STOP_CODES,
  settlementKey,
  settlementVerdict,
} from '../supabase/functions/process-settlements/classify.mjs';
import * as classify from '../supabase/functions/process-settlements/classify.mjs';

// ---------------------------------------------------------------------------
// lean B16 / B17 — docs/critical/money-safety.md
// ---------------------------------------------------------------------------
//
// The drain's two pure decisions (classify.mjs) are EXECUTED here: the key of
// an attempt and the verdict on an answer. The drain itself is Deno and nothing
// here runs it; its order (begin, POST, write-back) is checked as source text,
// and the stories it produces (refused then funded, unknown then silence, an
// idempotency error, a replayed old key) run against the real schema in
// supabase/tests/370_money_conservation.sql. The app's payment selects are
// checked against the column grant (20261112010800) as text.

const ID = '3f2b6c1e-9a4d-4e7b-8c21-5d0f7a9b1c33';

const answer = (status, body) => ({ status, body, threw: null });
const refusal = (status, code, message, type = 'invalid_request_error') =>
  answer(status, { error: { code, message, type } });

test('1 · the key is the kind, the payment and the attempt: nothing else', () => {
  assert.equal(settlementKey('transfer', ID, 0), `tr:${ID}:0`);
  assert.equal(settlementKey('refund', ID, 3), `rf:${ID}:3`);
  assert.equal(settlementKey('transfer', ID.toUpperCase(), 1), `tr:${ID}:1`, 'one payment, one spelling');
  assert.notEqual(settlementKey('transfer', ID, 0), settlementKey('transfer', ID, 1), 'a new attempt is a new key');
  assert.notEqual(settlementKey('transfer', ID, 0), settlementKey('refund', ID, 0), 'a transfer never shares a refund key');
});

test('2 · the key never depends on the clock or on chance', () => {
  const realNow = Date.now;
  const realRandom = Math.random;
  const first = settlementKey('transfer', ID, 2);
  try {
    Date.now = () => 0;
    Math.random = () => 0.999;
    assert.equal(settlementKey('transfer', ID, 2), first, 'at the epoch');
    Date.now = () => 8.64e15;
    Math.random = () => 0;
    assert.equal(settlementKey('transfer', ID, 2), first, 'at the end of time');
  } finally {
    Date.now = realNow;
    Math.random = realRandom;
  }
  const src = readFileSync(new URL('../supabase/functions/process-settlements/classify.mjs', import.meta.url), 'utf8')
    .replace(/\/\/[^\n]*/g, '')
    .replace(/\/\*[\s\S]*?\*\//g, '');
  assert.doesNotMatch(src, /Date|Math\.random|crypto|performance|import\s/, 'classify.mjs reads no clock, no randomness, no module');
});

test('3 · a malformed key request is refused, never guessed', () => {
  for (const [label, call] of [
    ['an unknown kind', () => settlementKey('payout', ID, 0)],
    ['a missing kind', () => settlementKey(undefined, ID, 0)],
    ['an id that is not a uuid', () => settlementKey('transfer', 'pay_1', 0)],
    ['a missing id', () => settlementKey('transfer', undefined, 0)],
    ['a negative attempt', () => settlementKey('transfer', ID, -1)],
    ['a fractional attempt', () => settlementKey('transfer', ID, 1.5)],
    ['an attempt as text', () => settlementKey('transfer', ID, '1')],
    ['a missing attempt', () => settlementKey('transfer', ID)],
  ]) {
    assert.throws(call, TypeError, label);
  }
});

test('4 · sent: a 2xx with the object id and a positive amount, and nothing else', () => {
  const t = settlementVerdict('transfer', answer(200, { id: 'tr_1', amount: 4625, object: 'transfer' }));
  assert.deepEqual(t, { result: 'sent', next: 'write_back', deferred: false, code: null, message: '200 tr_1', ref: 'tr_1', amount: 4625 });
  for (const id of ['re_1', 'pyr_1']) {
    const r = settlementVerdict('refund', answer(200, { id, amount: 750 }));
    assert.equal(r.next, 'write_back', id);
    assert.equal(r.ref, id);
  }
  for (const [label, kind, body] of [
    ['a refund id on a transfer', 'transfer', { id: 're_1', amount: 1 }],
    ['a transfer id on a refund', 'refund', { id: 'tr_1', amount: 1 }],
    ['no id', 'transfer', { amount: 1 }],
    ['no amount', 'transfer', { id: 'tr_1' }],
    ['a zero amount', 'transfer', { id: 'tr_1', amount: 0 }],
    ['an amount as text', 'transfer', { id: 'tr_1', amount: '4625' }],
    ['an empty body', 'refund', {}],
    ['no body', 'refund', undefined],
  ]) {
    const v = settlementVerdict(kind, answer(200, body));
    assert.equal(v.result, 'unknown', `${label}: unknown`);
    assert.equal(v.next, 'same_key', `${label}: the same key again, never a new one`);
    assert.equal(v.ref, null, `${label}: nothing to write back`);
  }
});

test('5 · refused: a 4xx that proves the key moved nothing takes a new key; balance_insufficient is only deferred', () => {
  const funds = settlementVerdict('transfer', refusal(400, 'balance_insufficient', 'Insufficient funds'));
  assert.equal(funds.result, 'refused');
  assert.equal(funds.next, 'new_key');
  assert.equal(funds.deferred, true, 'a wait for balance never needs the owner');
  for (const [status, code] of [[400, 'resource_missing'], [400, 'parameter_invalid_integer'], [402, 'card_declined'], [404, 'resource_missing'], [422, null]]) {
    const v = settlementVerdict('transfer', refusal(status, code, 'no'));
    assert.equal(v.next, 'new_key', `${status} ${code}`);
    assert.equal(v.deferred, false, `${status} ${code}: failed, not deferred`);
  }
});

test('6 · refunds: the four refusals that cannot fix themselves stop; the rest retry on a new key', () => {
  assert.deepEqual([...REFUND_STOP_CODES], ['charge_already_refunded', 'charge_disputed', 'refund_disputed_payment', 'amount_too_large']);
  assert.ok(Object.isFrozen(REFUND_STOP_CODES));
  for (const code of REFUND_STOP_CODES) {
    const r = settlementVerdict('refund', refusal(400, code, 'no'));
    assert.equal(r.next, 'stop', `refund ${code}: stop`);
    assert.equal(r.result, 'refused');
    assert.equal(settlementVerdict('transfer', refusal(400, code, 'no')).next, 'new_key', `transfer ${code}: a transfer is not stopped by a refund code`);
  }
  for (const code of ['balance_insufficient', 'resource_missing', 'charge_expired_for_capture', null]) {
    assert.equal(settlementVerdict('refund', refusal(400, code, 'no')).next, 'new_key', `refund ${code}: a new key`);
  }
});

test('7 · unknown: the same key for every answer that proves nothing about the key', () => {
  const cases = [
    ['401', refusal(401, null, 'Invalid API Key provided')],
    ['403', refusal(403, 'account_invalid', 'No access')],
    ['409 in use', refusal(409, 'idempotency_key_in_use', 'In use', 'idempotency_error')],
    ['409 lock', refusal(409, 'lock_timeout', 'Locked')],
    ['429', refusal(429, 'rate_limit', 'Slow down', 'rate_limit_error')],
    ['500', refusal(500, 'api_error', 'Oops', 'api_error')],
    ['503 no body', answer(503, undefined)],
    ['a 3xx', answer(302, {})],
    ['no status', answer(undefined, {})],
    ['a throw', { threw: new Error('fetch failed') }],
    ['a timeout', { threw: Object.assign(new Error('timed out'), { name: 'TimeoutError' }) }],
    ['nothing at all', undefined],
  ];
  for (const kind of ['transfer', 'refund']) {
    for (const [label, outcome] of cases) {
      const v = settlementVerdict(kind, outcome);
      assert.equal(v.result, 'unknown', `${kind} ${label}: unknown`);
      assert.equal(v.next, 'same_key', `${kind} ${label}: the same key`);
      assert.equal(v.deferred, true, `${kind} ${label}: deferred`);
    }
  }
});

test('8 · an idempotency error stops the row at once, for both kinds', () => {
  for (const kind of ['transfer', 'refund']) {
    const v = settlementVerdict(kind, refusal(400, 'idempotency_error',
      'Keys for idempotent requests can only be used with the same parameters they were first used with.', 'idempotency_error'));
    assert.equal(v.next, 'stop', `${kind}: stop`);
    assert.equal(v.deferred, false, `${kind}: failed, a person looks`);
    // No code, only the type: still a stop.
    assert.equal(settlementVerdict(kind, answer(400, { error: { type: 'idempotency_error', message: 'x' } })).next, 'stop');
  }
});

test('9 · over every status from 100 to 599: a new key only for a 4xx that proves nothing moved', () => {
  // A5-01 (rewritten): the proof is a complete answer, the provider's error with its type. The same
  // statuses with {} (a body lost or never sent) never rotate.
  for (const kind of ['transfer', 'refund']) {
    for (let status = 100; status <= 599; status++) {
      const v = settlementVerdict(kind, answer(status, { error: { type: 'invalid_request_error' } }));
      const refused = status >= 400 && status < 500 && ![401, 403, 409, 429].includes(status);
      assert.equal(v.next, refused ? 'new_key' : 'same_key', `${kind} ${status}`);
      assert.notEqual(v.next, 'write_back', `${kind} ${status}: never written back without an id`);
      const bare = settlementVerdict(kind, answer(status, {}));
      assert.equal(bare.next, 'same_key', `${kind} ${status} with {}: no proof, the same key`);
    }
  }
});

test('10 · every verdict has the same shape', () => {
  for (const [kind, outcome] of [
    ['transfer', answer(200, { id: 'tr_1', amount: 1 })],
    ['refund', refusal(400, 'charge_disputed', 'x')],
    ['transfer', refusal(400, 'balance_insufficient', 'x')],
    ['refund', { threw: 'ECONNRESET' }],
    ['transfer', answer(400, 'x'.repeat(5000))],
  ]) {
    const v = settlementVerdict(kind, outcome);
    assert.deepEqual(Object.keys(v).sort(), ['amount', 'code', 'deferred', 'message', 'next', 'ref', 'result']);
    assert.ok(['sent', 'refused', 'unknown'].includes(v.result));
    assert.ok(['write_back', 'new_key', 'same_key', 'stop'].includes(v.next));
    assert.equal(typeof v.deferred, 'boolean');
    assert.equal(typeof v.message, 'string');
    assert.ok(v.message.length > 0 && v.message.length <= 320, 'a bounded message');
  }
  assert.throws(() => settlementVerdict('payout', answer(200, {})), TypeError);
});

// ---------------------------------------------------------------------------
// The drain, as source text: begin, then POST, then write-back, in both passes.
// ---------------------------------------------------------------------------
test('11 · each pass begins before it posts and writes back after, with the attempt it read; no money decision, no RPC argument, no Stripe request and no idempotency key reads the drain\'s clock: its one clock read chooses the order of rows', () => {
  const src = readFileSync(new URL('../supabase/functions/process-settlements/index.ts', import.meta.url), 'utf8');
  assert.match(src, /^import \{ accountReading, disputeListReading, eventListReading, intentReading, refundFailedEvent, rereadEvent, rereadPath, rowOrder, SCANNED_EVENT_TYPES, settlementKey, settlementVerdict, turnOrder \} from '\.\/classify\.mjs';$/m);
  const one = src.indexOf('// Pass one:');
  const two = src.indexOf('// Pass two:');
  const serve = src.indexOf('Deno.serve(');
  assert.ok(one > -1 && two > one && serve > two, 'the two passes and the handler, in order');
  for (const [kind, pass, path] of [
    ['transfer', src.slice(one, two), "'/v1/transfers'"],
    ['refund', src.slice(two, serve), "'/v1/refunds'"],
  ]) {
    const attempt = pass.indexOf(`const attempt = row.${kind}_attempts ?? 0;`);
    // Codex R5-A1: begin names the amount the POST sends; the database refuses another one.
    const amount = pass.indexOf(`const amount = cents(row.${kind}_cents);`);
    const begin = pass.indexOf(`await beginSend(run, '${kind}', row.id, attempt, amount);`); // A5-05: the run handed down
    const skip = pass.indexOf('if (!begun) {');
    const post = pass.indexOf(path);
    const sent = pass.indexOf('amount: String(amount),');
    const key = pass.indexOf(`settlementKey('${kind}', row.id, attempt)`);
    const settle = pass.indexOf(`await settle(run, counts, '${kind}', row.id, attempt, outcome);`);
    assert.ok(attempt > -1 && begin > attempt, `${kind}: the attempt is read, then begin`);
    assert.ok(amount > -1 && begin > amount, `${kind}: the amount is read, then begin names it`);
    assert.ok(sent > post, `${kind}: the POST sends that same amount`);
    assert.equal(pass.split('const amount =').length - 1, 1, `${kind}: one amount per row`);
    assert.ok(skip > begin && post > skip, `${kind}: a false begin skips the row before the POST`);
    assert.ok(key > post, `${kind}: the POST carries the attempt's key`);
    assert.ok(settle > key, `${kind}: the answer is written back after the POST`);
    assert.equal(pass.split('await settle(').length - 1, 1, `${kind}: one write-back per row`);
    assert.equal(pass.split(path).length - 1, 1, `${kind}: one POST per row`);
    assert.match(pass, /outcome = \{ threw: err \?\? 'unknown' \};/, `${kind}: a throw is an answer too`);
  }
  assert.match(src, /function beginSend\(run: Run, kind: Kind, paymentId: string, attempt: number, amount: number\)/);
  assert.match(src, /'settlement_send_begin',\s*\{ p_payment_id: paymentId, p_kind: kind, p_attempt: attempt, p_amount_cents: amount \}/);
  assert.match(src, /'record_settlement_sent',\s*\{ p_payment_id: paymentId, p_kind: kind, p_ref: verdict\.ref, p_amount_cents: verdict\.amount \}/);
  assert.match(src, /'record_settlement_result',\s*\{ p_payment_id: paymentId, p_kind: kind, p_attempt: attempt, p_next: verdict\.next, p_error: verdict\.message \}/);
  const code = src.replace(/\/\/[^\n]*/g, '').replace(/\/\*[\s\S]*?\*\//g, '');
  assert.doesNotMatch(code, /record_settlement_attempt/, 'the R6b recorder is no longer called');
  assert.doesNotMatch(code, /`(tr|rf):\$\{/, 'no key is built outside settlementKey');
  // Rewritten (A5-04 ii): the drain keeps no money clock; the database does. Its one wall-clock read
  // picks the run's turn, and the turn goes only to the order of the passes and of the rows.
  assert.deepEqual(clockReads(code), CLOCK_READS, 'one wall-clock read: the turn, which orders the passes and the rows only');
  // The pin is not idle: each planted break below, the clock or the turn reaching a key, an RPC
  // argument or a Stripe request, fails it.
  for (const [what, from, to] of [
    ['the turn in an idempotency key', "settlementKey('transfer', row.id, attempt)", "settlementKey('transfer', row.id, attempt + run.turn)"],
    ['the turn in an RPC argument', 'p_attempt: attempt, p_amount_cents: amount }', 'p_attempt: attempt, p_amount_cents: amount, p_turn: run.turn }'],
    ['the clock in a Stripe request', "'metadata[payment_id]': row.id,", "'metadata[payment_id]': row.id, 'metadata[at]': String(Date.now()),"],
    ['the turn taken out of the run', 'const counts = tally();', 'const counts = tally(); const { turn } = run;'],
    ['a second clock', 'const counts = tally();', 'const counts = tally(); const at = new Date();'],
    ['the run timer in an RPC argument', 'p_attempt: attempt, p_amount_cents: amount }', 'p_attempt: attempt, p_amount_cents: amount, p_ms: performance.now() }'],
  ]) {
    assert.ok(code.includes(from), `${what}: the planted line's place is found`);
    assert.notDeepEqual(clockReads(code.replace(from, to)), CLOCK_READS, `${what}: the pin fails`);
  }
});

/** Every line of the drain's code that reads a clock or names the turn (A5-04 ii, test 11). */
const clockReads = (code) => ({
  clocks: (code.match(/[^\n]*(Date\.now|new Date|\bDate\(|performance\.timeOrigin)[^\n]*/g) ?? []).map((l) => l.trim()),
  // The run's own timer (performance.now) only says when a row may start and when a request ends.
  timers: (code.match(/[^\n]*performance\.now[^\n]*/g) ?? []).map((l) => l.trim()),
  turns: (code.match(/[^\n]*\b(turn|TURN_MS)\b[^\n]*/g) ?? []).map((l) => l.trim()),
});
const CLOCK_READS = {
  clocks: ['turn: Math.floor(Date.now() / TURN_MS),'],
  timers: [
    'const start = performance.now();',
    'return performance.now() + calls * REQUEST_TIMEOUT_MS < run.requestsEndBy;',
    'if (performance.now() >= run.requestsEndBy) {',
    'const ms = Math.min(REQUEST_TIMEOUT_MS, endBy - performance.now());',
  ],
  turns: [
    'const TURN_MS = 300_000;',
    'turn: number;',
    'turn: Math.floor(Date.now() / TURN_MS),',
    'const rows = rowOrder(run.turn, PASS_NAMES.length, await getRows<PayoutRow>(',
    'const rows = rowOrder(run.turn, PASS_NAMES.length, await getRows<TransferRow>(',
    'const rows = rowOrder(run.turn, PASS_NAMES.length, await getRows<RefundRow>(',
    'const rows = rowOrder(run.turn, PASS_NAMES.length,',
    'for (const name of turnOrder(run.turn, PASS_NAMES) as PassName[]) {',
  ],
};

// ---------------------------------------------------------------------------
// B17: every column the app selects from payments is granted to authenticated.
// ---------------------------------------------------------------------------
const columnsOf = (list) => list.split(',').map((c) => c.trim()).filter(Boolean);

/** Build 10 (9b0064f), frozen: the installed app's payment selects. */
const BUILD_10_SELECTS = Object.freeze([
  'id, job_id, offer_id, payer_id, payee_id, kind, amount_cents, platform_fee_cents, provider, provider_ref, status, authorized_at, held_at, released_at, release_reason, paid_out_at, created_at, updated_at, charge_amount_cents, customer_fee_cents, tax_cents, funding_due_at, release_requested_at, transfer_cents, refund_cents, refund_reason',
  'job_id, status, release_requested_at, provider',
  'id, job_id, offer_id, payer_id, payee_id, kind, amount_cents, platform_fee_cents, provider, provider_ref, status, authorized_at, held_at, released_at, release_reason, paid_out_at, created_at, updated_at, release_requested_at',
]);

test('12 · the column grant covers every payment select of the app and of build 10', () => {
  const migration = readFileSync(new URL('../supabase/migrations/20261112010800_payments_column_grants.sql', import.meta.url), 'utf8');
  const grant = migration.match(/grant select \(([^)]*)\)\s+on table public\.payments to authenticated;/);
  assert.ok(grant, 'the column grant is found');
  const granted = new Set(columnsOf(grant[1]));
  assert.equal(granted.size, 26, 'twenty-six columns');
  assert.match(migration, /revoke select on table public\.payments from authenticated;/, 'the whole-table grant is withdrawn first');
  // Pack 1: 20261115000600 grants the two refund facts the app also reads (refund_failed_at, refund_arranged_at).
  const later = readFileSync(new URL('../supabase/migrations/20261115000600_refund_failed_and_event_order.sql', import.meta.url), 'utf8');
  const laterGrants = [...later.matchAll(/grant select \(([^)]*)\) on public\.payments to authenticated;/g)].flatMap((m) => columnsOf(m[1]));
  assert.deepEqual(laterGrants, ['refund_failed_at', 'refund_arranged_at'], 'the two later column grants are found');
  for (const column of laterGrants) granted.add(column);

  const selects = [];
  const payments = readFileSync(new URL('../lib/payments.ts', import.meta.url), 'utf8');
  const constant = payments.match(/const PAYMENT_COLUMNS =\s*'([^']*)';/);
  assert.ok(constant, 'PAYMENT_COLUMNS is found');
  for (const [file, text] of [['lib/payments.ts', payments], ['lib/earnings.ts', readFileSync(new URL('../lib/earnings.ts', import.meta.url), 'utf8')]]) {
    const reads = [...text.matchAll(/\.from\('payments'\)\s*\.select\(\s*(?:'([^']*)'|(PAYMENT_COLUMNS))\s*\)/g)];
    assert.equal(reads.length, text.split(".from('payments')").length - 1, `${file}: every payments read has a select this test can read`);
    for (const m of reads) selects.push([file, m[1] ?? constant[1]]);
  }
  assert.ok(selects.length >= 4, 'the four app reads are found');
  for (const list of BUILD_10_SELECTS) selects.push(['build 10', list]);
  for (const [where, list] of selects) {
    for (const column of columnsOf(list)) {
      assert.ok(granted.has(column), `${where}: payments.${column} is selected but not granted`);
    }
  }
  assert.ok(!selects.some(([, list]) => list.trim() === '*'), 'no app read selects *');
});

// ---------------------------------------------------------------------------
// S2 (Codex P2-06): Stripe's own disputes of a transfer's charge, read before the transfer begins.
// Only one whole list in which every dispute of this charge is won or warning_closed (the database's
// own rule, apply_payment_event and payment_money_clear) clears the payout; every other answer holds it.
// ---------------------------------------------------------------------------
test('S2 · disputeListReading: only a whole list whose disputes of this charge are all won or warning_closed clears the payout', () => {
  const { disputeListReading } = classify;
  const list = (data, hasMore = false) => answer(200, { object: 'list', data, has_more: hasMore });
  const dispute = (status, charge = 'ch_s2') => ({ id: `dp_${status}`, object: 'dispute', charge, status });
  for (const [label, outcome] of [
    ['no dispute', list([])],
    ['won', list([dispute('won')])],
    ['an inquiry closed', list([dispute('warning_closed')])],
    ['won and an inquiry closed', list([dispute('won'), dispute('warning_closed')])],
  ]) assert.equal(disputeListReading('ch_s2', outcome).clear, true, label);
  for (const [label, outcome] of [
    ['needs_response', list([dispute('needs_response')])],
    ['an inquiry open', list([dispute('warning_needs_response')])],
    ['an inquiry under review', list([dispute('warning_under_review')])],
    ['under_review', list([dispute('under_review')])],
    ['an appeal', list([dispute('appeal_under_review')])],
    ['lost', list([dispute('lost')])],
    ['prevented', list([dispute('prevented')])],
    ['won beside an open one', list([dispute('won'), dispute('needs_response')])],
    ['a dispute of another charge', list([dispute('won', 'ch_other')])],
    ['not a dispute object', list([{ id: 'x', object: 'charge', charge: 'ch_s2', status: 'won' }])],
    ['more pages', list([], true)],
    ['has_more missing', answer(200, { object: 'list', data: [] })],
    ['not a list', answer(200, { object: 'dispute' })],
    ['a 400', refusal(400, 'resource_missing', 'x')],
    ['a 429', answer(429, {})],
    ['a 500', answer(500, {})],
    ['a throw', { threw: new Error('network down') }],
    ['nothing', undefined],
  ]) assert.equal(disputeListReading('ch_s2', outcome).clear, false, label);
  assert.equal(disputeListReading('', list([])).clear, false, 'no charge, no proof');
  assert.equal(disputeListReading('ch_s2', list([dispute('needs_response')])).answer, 'disputes 200: a dispute of the charge is not won or closed');
  assert.ok(disputeListReading('ch_s2', { threw: new Error('x'.repeat(500)) }).answer.length <= 200, 'the words are bounded');
});

// S2b (Gemini claim 4): read says whether one whole list was read, so the drain can tell an open
// dispute (the payout waits for the bank) from an answer that proves nothing (the run's error).
test('S2b · n: disputeListReading says whether one whole list was read', () => {
  const { disputeListReading } = classify;
  const list = (data, hasMore = false) => answer(200, { object: 'list', data, has_more: hasMore });
  for (const [label, outcome, read] of [
    ['no dispute', list([]), true],
    ['an open dispute', list([{ id: 'dp_1', object: 'dispute', charge: 'ch_s2', status: 'needs_response' }]), true],
    ['more pages', list([], true), false],
    ['not a list', answer(200, { object: 'dispute' }), false],
    ['a 403', refusal(403, 'x', 'x'), false],
    ['a 500', answer(500, {}), false],
    ['a throw', { threw: new Error('network down') }, false],
  ]) assert.equal(disputeListReading('ch_s2', outcome).read, read, label);
  assert.equal(disputeListReading('', list([])).read, false, 'no charge, nothing read');
});
