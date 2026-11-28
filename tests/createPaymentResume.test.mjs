// Pack 1, A2: create-payment resumes the intent the ledger row already names, and never creates a
// second one. The intent's idempotency key (brazos-intent-<payment id>) lasts about 24 hours at the
// provider; a POST after that minted a new intent the ledger never named, and the app was handed
// its secret. Deno cannot run here, so the handler's own body is executed under node: its three
// imports are swapped for stubs (the drain's intentReading is the real one), its types stripped
// (edgeServiceAuth.test.mjs's way), Deno.serve hands over the handler, and a fake fetch answers the
// database and the provider and records every call. Test values only; none is shaped like a real key.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { join } from 'node:path';
import test from 'node:test';
import { intentReading } from '../supabase/functions/process-settlements/classify.mjs';

const root = join(import.meta.dirname, '..');
const read = (path) => readFileSync(join(root, path), 'utf8').replace(/\r\n/g, '\n');
const FILE = 'supabase/functions/create-payment/index.ts';
const AUTH_IMPORT =
  /^import \{ notConfigured, PUBLISHABLE_KEY, SECRET_KEY, serviceHeaders, verifiedUser \} from '\.\.\/_shared\/serviceAuth\.ts';$/m;
const LIMIT_IMPORT = /^import \{ refuseUnadmitted \} from '\.\.\/_shared\/rateLimit\.ts';$/m;
const READING_IMPORT = /^import \{ intentReading \} from '\.\.\/process-settlements\/classify\.mjs';$/m;

const source = read(FILE);
globalThis.__cpStubs = {
  notConfigured: () => null,
  PUBLISHABLE_KEY: 'publishable-for-the-test',
  SECRET_KEY: 'service-for-the-test',
  serviceHeaders: () => ({ 'Content-Type': 'application/json' }),
  verifiedUser: async () => ({ id: 'user-1' }),
  // active_account_rule: an active account within its limit (tests/edgeAdmission.test.mjs runs the refusals).
  refuseUnadmitted: async () => null,
  intentReading,
};
const js = stripTypeScriptTypes(
  source
    .replace(AUTH_IMPORT, 'const { notConfigured, PUBLISHABLE_KEY, SECRET_KEY, serviceHeaders, verifiedUser } = globalThis.__cpStubs;')
    .replace(LIMIT_IMPORT, 'const { refuseUnadmitted } = globalThis.__cpStubs;')
    .replace(READING_IMPORT, 'const { intentReading } = globalThis.__cpStubs;'),
  { mode: 'strip' }
);

let handler = null;
const ENV = { SUPABASE_URL: 'http://supabase.test', STRIPE_SECRET_KEY: 'stripe-secret-for-the-test' };
globalThis.Deno = { env: { get: (name) => ENV[name] }, serve: (h) => { handler = h; } };
await import('data:text/javascript;charset=utf-8;base64,' + Buffer.from(js, 'utf8').toString('base64'));

const STRIPE = 'https://api.stripe.com';
const PAYMENT = { id: 'pay-1', charge_amount_cents: 5375, provider_ref: null };

/**
 * One call to the handler against a fake world. `stored` is the intent the provider holds under the
 * row's provider_ref (or a function answering its GET). Returns the response, its body and every call.
 */
async function run({ payment = PAYMENT, body = { jobId: 'job-1' }, stored, rows, earlier, cancel, appliedTo = 'pay-0', live = 'unfunded', answer } = {}) {
  const calls = [];
  const original = globalThis.fetch;
  globalThis.fetch = async (url, init = {}) => {
    const method = init.method ?? 'GET';
    const call = { url: String(url), method, headers: init.headers ?? {}, body: init.body ?? '' };
    calls.push(call);
    const at = call.url;
    // SM-04: one call answered (or thrown) as the test says; undefined = the fake world's answer.
    const given = answer ? answer(call) : undefined;
    if (given) return given;
    if (at === `${ENV.SUPABASE_URL}/rest/v1/rpc/begin_job_payment`) return Response.json(payment);
    if (at === `${ENV.SUPABASE_URL}/rest/v1/rpc/begin_tip_payment`) return Response.json(payment);
    if (at === `${ENV.SUPABASE_URL}/rest/v1/rpc/get_payment_customer`) return Response.json('cus_test');
    if (at === `${ENV.SUPABASE_URL}/rest/v1/rpc/attach_provider_ref`) return Response.json(null);
    // S1 (R2): the row read back after the attach (its status; unset: still unfunded).
    if (at.startsWith(`${ENV.SUPABASE_URL}/rest/v1/payments?`) && at.endsWith('&select=status')) return typeof live === 'function' ? live() : Response.json([{ status: live }]);
    // S1: the earlier row the database would not replace, read with the service headers (unset: an unexpected answer).
    if (rows && at.startsWith(`${ENV.SUPABASE_URL}/rest/v1/payments?`)) return typeof rows === 'function' ? rows() : Response.json(rows);
    // S1: the webhook's two doors and the final stamp, each answering yes unless the test says otherwise.
    if (at === `${ENV.SUPABASE_URL}/rest/v1/payment_events`) return new Response(null, { status: 201 });
    if (at === `${ENV.SUPABASE_URL}/rest/v1/rpc/apply_payment_event`) return Response.json({ ok: true, payment_id: appliedTo });
    if (at === `${ENV.SUPABASE_URL}/rest/v1/rpc/record_intent_cancel`) return Response.json(true);
    if (cancel && at === `${STRIPE}/v1/payment_intents/pi_earlier/cancel`) return cancel();
    if (earlier && at === `${STRIPE}/v1/payment_intents/pi_earlier` && method === 'GET') return typeof earlier === 'function' ? earlier() : Response.json({ id: 'pi_earlier', status: earlier });
    if (at === `${STRIPE}/v1/ephemeral_keys`) return Response.json({ secret: 'ek_test' });
    if (at === `${STRIPE}/v1/payment_intents` && method === 'POST') {
      return Response.json({ id: 'pi_new', client_secret: 'pi_new_secret' });
    }
    if (payment.provider_ref && at === `${STRIPE}/v1/payment_intents/${payment.provider_ref}` && method === 'GET') {
      return typeof stored === 'function' ? stored() : Response.json(stored);
    }
    if (at.startsWith(`${STRIPE}/v1/payment_intents/`) && method === 'GET') {
      return Response.json({ id: at.split('/').pop(), status: 'requires_payment_method' });
    }
    if (at.startsWith(`${STRIPE}/v1/payment_methods/`)) return Response.json({ customer: 'cus_test', type: 'card' });
    if (at.endsWith('/confirm')) return Response.json({ status: 'succeeded' });
    if (at.startsWith(`${STRIPE}/v1/payment_intents/`)) return Response.json({ id: at.split('/').pop() });
    return new Response('unexpected', { status: 599 });
  };
  try {
    const req = new Request('http://edge.test/create-payment', {
      method: 'POST',
      headers: { Authorization: 'Bearer user-token', 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
    const errors = [];
    const log = console.error;
    console.error = (...args) => errors.push(args.map(String).join(' '));
    let res;
    try {
      res = await handler(req);
    } finally {
      console.error = log;
    }
    return { status: res.status, type: res.headers.get('Content-Type'), json: await res.json(), calls, errors };
  } finally {
    globalThis.fetch = original;
  }
}

const creates = (calls) => calls.filter((c) => c.url === `${STRIPE}/v1/payment_intents` && c.method === 'POST');
const attaches = (calls) => calls.filter((c) => c.url.endsWith('/rest/v1/rpc/attach_provider_ref'));
const reads = (calls, id) => calls.filter((c) => c.url === `${STRIPE}/v1/payment_intents/${id}` && c.method === 'GET');
const ephemerals = (calls) => calls.filter((c) => c.url === `${STRIPE}/v1/ephemeral_keys`);

test('0 · the harness: the three imports are where the stubs expect them, and the handler was served', () => {
  assert.match(source, AUTH_IMPORT);
  assert.match(source, LIMIT_IMPORT);
  assert.match(source, READING_IMPORT);
  assert.equal(typeof handler, 'function');
});

test('A2 · a row that already names its intent: that intent is read and resumed, never created again', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  const r = await run({ payment, stored: { id: 'pi_stored', client_secret: 'pi_stored_secret', status: 'requires_payment_method' } });
  assert.equal(r.status, 200);
  assert.equal(creates(r.calls).length, 0, 'no POST /v1/payment_intents');
  assert.equal(reads(r.calls, 'pi_stored').length, 1, 'one read of the stored intent');
  assert.equal(attaches(r.calls).length, 0, 'nothing to attach: the row already names it');
  assert.deepEqual(r.json, { paymentId: 'pay-1', customerId: 'cus_test', clientSecret: 'pi_stored_secret', ephemeralKeySecret: 'ek_test' });
});

test('A2 · the stored intent cannot be read: the request fails, and nothing is created', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  for (const [why, stored] of [
    ['a 404', () => Response.json({ error: { type: 'invalid_request_error' } }, { status: 404 })],
    ['a 500', () => Response.json({}, { status: 500 })],
    ['a 200 without a secret', () => Response.json({ id: 'pi_stored' })],
  ]) {
    const r = await run({ payment, stored });
    assert.equal(r.status, 502, `${why}: 502`);
    // SM-04: before the confirm call, so nothing was charged.
    assert.deepEqual(r.json, { error: 'The payment provider is unavailable right now.', ambiguous: false }, `${why}: the one sentence`);
    assert.equal(creates(r.calls).length, 0, `${why}: never a POST in its place`);
    assert.equal(attaches(r.calls).length, 0, `${why}: nothing attached`);
  }
  const thrown = await run({ payment, stored: () => { throw new TypeError('fetch failed'); } });
  assert.equal(thrown.status, 500, 'no answer at all: the request fails');
  assert.equal(creates(thrown.calls).length, 0, 'no answer at all: never a POST in its place');
});

test('A2 (control) · a row with no intent yet: one is created under the row\'s key, for the row\'s amount, and attached', async () => {
  const r = await run();
  assert.equal(r.status, 200);
  const [create, ...more] = creates(r.calls);
  assert.equal(more.length, 0, 'one create');
  assert.equal(create.headers['Idempotency-Key'], 'brazos-intent-pay-1');
  const fields = new URLSearchParams(create.body);
  assert.equal(fields.get('amount'), '5375', 'the row\'s own charge_amount_cents');
  assert.equal(fields.get('metadata[payment_id]'), 'pay-1');
  const [attach, ...again] = attaches(r.calls);
  assert.equal(again.length, 0, 'one attach');
  assert.deepEqual(JSON.parse(attach.body), { p_payment_id: 'pay-1', p_ref: 'pi_new' });
  assert.deepEqual(r.json, { paymentId: 'pay-1', customerId: 'cus_test', clientSecret: 'pi_new_secret', ephemeralKeySecret: 'ek_test' });
});

test('A2 · Confirm with a saved card mints no ephemeral key (only the sheet uses one), and confirms the ledger\'s intent', async () => {
  const body = { jobId: 'job-1', useSavedCard: true, paymentMethodId: 'pm_saved' };
  const fresh = await run({ body });
  assert.deepEqual(fresh.json, { paymentId: 'pay-1', confirmed: true });
  assert.equal(ephemerals(fresh.calls).length, 0, 'no /v1/ephemeral_keys on the confirm path');
  assert.ok(fresh.calls.some((c) => c.url === `${STRIPE}/v1/payment_intents/pi_new/confirm`), 'the new intent is confirmed');

  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  const resumed = await run({ payment, body, stored: { id: 'pi_stored', client_secret: 'pi_stored_secret', status: 'requires_payment_method' } });
  assert.deepEqual(resumed.json, { paymentId: 'pay-1', confirmed: true });
  assert.equal(creates(resumed.calls).length, 0, 'no POST /v1/payment_intents');
  assert.equal(ephemerals(resumed.calls).length, 0, 'no /v1/ephemeral_keys');
  assert.ok(resumed.calls.some((c) => c.url === `${STRIPE}/v1/payment_intents/pi_stored/confirm`), 'the stored intent is confirmed');
});

// Codex R2 (gap): a stored intent the provider already settled, challenged or cancelled, resumed on
// the SHEET path. Today the function does not read its status there (index.ts:337-345, 425-429): it
// hands back the same four fields as for a payable intent, and the sheet on the device decides.
// Pinned as it is. A terminal branch in the saved-card path's shape ({ paymentId, confirmed }) would
// be refused by the app's validateCheckoutResponse with "Nothing was charged", a wrong sentence for a
// succeeded intent, so none is built: open.
// P-1 took the settled states out of this pin (the tests below), S1 the cancelled one (test e); the challenged stays open.
test('A2 (pinned, open) · a stored intent that needs the bank: the sheet path hands back its secret as it is', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  for (const status of ['requires_action']) {
    const r = await run({ payment, stored: { id: 'pi_stored', client_secret: 'pi_stored_secret', status } });
    assert.equal(r.status, 200, `${status}: 200`);
    assert.deepEqual(r.json, { paymentId: 'pay-1', customerId: 'cus_test', clientSecret: 'pi_stored_secret', ephemeralKeySecret: 'ek_test' },
      `${status}: the sheet's four fields, the stored intent's own secret`);
    assert.equal(creates(r.calls).length, 0, `${status}: never a second intent`);
    assert.equal(attaches(r.calls).length, 0, `${status}: nothing attached`);
    assert.equal(r.calls.filter((c) => c.url.endsWith('/confirm')).length, 0, `${status}: nothing confirmed by the server`);
    assert.equal(r.calls.filter((c) => c.url === `${STRIPE}/v1/payment_intents/pi_stored` && c.method === 'POST').length, 0,
      `${status}: no update without saveCard`);
  }
});

// P-1: a resumed intent the provider already settled (the sheet lost its answer, the webhook is late)
// is never written again. Before, the job sheet's setup_future_usage update was refused by the
// provider for a settled intent and the customer read a 502 that said nothing was charged.
const SETTLED = ['succeeded', 'processing', 'requires_capture'];
const stripePosts = (calls) => calls.filter((c) => c.url.startsWith(STRIPE) && c.method === 'POST');

test('P-1 · sheet path, a stored intent already settled: { paymentId, confirmed: true }, and no write reaches the provider', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  for (const status of SETTLED) {
    for (const body of [{ jobId: 'job-1', saveCard: true }, { jobId: 'job-1', saveCard: false }, { jobId: 'job-1' }]) {
      const label = `${status}, saveCard ${String(body.saveCard)}`;
      const r = await run({ payment, body, stored: { id: 'pi_stored', client_secret: 'pi_stored_secret', status } });
      assert.equal(r.status, 200, `${label}: 200`);
      assert.deepEqual(r.json, { paymentId: 'pay-1', confirmed: true }, `${label}: the saved-card path's answer`);
      assert.equal(stripePosts(r.calls).length, 0, `${label}: no POST to the provider at all`);
      assert.equal(reads(r.calls, 'pi_stored').length, 1, `${label}: the one read of the stored intent`);
      assert.equal(attaches(r.calls).length, 0, `${label}: nothing attached`);
    }
  }
});

test('P-1 · saved-card path, a stored intent already settled: the same answer, nothing confirmed or written', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  const body = { jobId: 'job-1', useSavedCard: true, paymentMethodId: 'pm_saved' };
  for (const status of SETTLED) {
    const r = await run({ payment, body, stored: { id: 'pi_stored', client_secret: 'pi_stored_secret', status } });
    assert.equal(r.status, 200, `${status}: 200`);
    assert.deepEqual(r.json, { paymentId: 'pay-1', confirmed: true }, `${status}: confirmed`);
    assert.equal(stripePosts(r.calls).length, 0, `${status}: no POST to the provider at all`);
    assert.equal(reads(r.calls, 'pi_stored').length, 1, `${status}: answered from the first read, not a second one`);
  }
});

test('P-1 (control) · sheet path, a stored intent still payable: the opt-in is sent and the sheet gets its four fields', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  const r = await run({ payment, body: { jobId: 'job-1', saveCard: true }, stored: { id: 'pi_stored', client_secret: 'pi_stored_secret', status: 'requires_payment_method' } });
  assert.equal(r.status, 200);
  const updates = r.calls.filter((c) => c.url === `${STRIPE}/v1/payment_intents/pi_stored` && c.method === 'POST');
  assert.equal(updates.length, 1, 'one update of the stored intent');
  assert.equal(new URLSearchParams(updates[0].body).get('setup_future_usage'), 'off_session');
  assert.deepEqual(r.json, { paymentId: 'pay-1', customerId: 'cus_test', clientSecret: 'pi_stored_secret', ephemeralKeySecret: 'ek_test' });
});

test('P-1, SM-03 (a) · a TIP resume whose stored intent is settled: { paymentId, confirmed: true }, and no write reaches the provider', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  for (const status of SETTLED) {
    const r = await run({ payment, body: { jobId: 'job-1', tipAmountCents: 500 }, stored: { id: 'pi_stored', client_secret: 'pi_stored_secret', status } });
    assert.equal(r.status, 200, `${status}: 200`);
    assert.ok(r.calls.some((c) => c.url.endsWith('/rest/v1/rpc/begin_tip_payment')), `${status}: the tip row`);
    assert.deepEqual(r.json, { paymentId: 'pay-1', confirmed: true }, `${status}: confirmed`);
    assert.deepEqual(r.calls.filter((c) => c.url.startsWith(STRIPE)).map((c) => `${c.method} ${c.url.slice(STRIPE.length)}`),
      ['GET /v1/payment_intents/pi_stored'], `${status}: the one read, no ephemeral key`);
  }
});

// ---------------------------------------------------------------- S1: Stripe's answer before a new charge
// begin_job_payment and begin_tip_payment no longer void a row whose intent may still take money
// (20261128020000_stripe_truth_first.sql): they refuse with hint earlier_payment_open and that row's id. The
// function then asks the provider the drain's way (cancel, then read when the cancel proves nothing),
// records only what intentReading proves through the webhook's two doors, and begins once more. Anything
// else refuses: an unreadable answer is never "nothing settled" (Codex P1-03, P1-05 = P8-01).
const EARLIER_OPEN = {
  code: 'P0001',
  message: 'An earlier payment on this job is still open. Try again in a moment.',
  details: 'pay-0',
  hint: 'earlier_payment_open',
};
const UNFUNDED_EARLIER = [{ provider_ref: 'pi_earlier', status: 'unfunded' }];
const TIP_BODY = { jobId: 'job-1', tipAmountCents: 900 };
const intentAnswer = (status, received, id = 'pi_earlier') => () =>
  Response.json({ object: 'payment_intent', id, status, amount: 5375, amount_received: received, currency: 'usd', client_secret: `${id}_secret` });
const fails = (status) => () => Response.json({ error: { type: 'api_error' } }, { status });
const throws = () => { throw new TypeError('fetch failed'); };
/** begin_* refuses its first call (the earlier row), then answers `then`; `always` refuses every call. */
const refuses = (rpc, { always = false, then = PAYMENT } = {}) => {
  let n = 0;
  return (c) => {
    if (!c.url.endsWith(`/rest/v1/rpc/${rpc}`)) return undefined;
    n += 1;
    return always || n === 1 ? Response.json(EARLIER_OPEN, { status: 400 }) : Response.json(then);
  };
};
const begins = (calls, rpc) => calls.filter((c) => c.url.endsWith(`/rest/v1/rpc/${rpc}`));
const facts = (calls) => calls.filter((c) => c.url === `${ENV.SUPABASE_URL}/rest/v1/payment_events`).map((c) => JSON.parse(c.body));
const stamps = (calls) => calls.filter((c) => c.url.endsWith('/rest/v1/rpc/record_intent_cancel')).map((c) => JSON.parse(c.body));
const trail = (calls) => calls.map((c) => `${c.method} ${c.url.replace(ENV.SUPABASE_URL, 'db').replace(STRIPE, 'stripe')}`);
const SHEET_NEW = { paymentId: 'pay-1', customerId: 'cus_test', clientSecret: 'pi_new_secret', ephemeralKeySecret: 'ek_test' };

for (const [kind, rpc, body] of [['job', 'begin_job_payment', { jobId: 'job-1' }], ['tip', 'begin_tip_payment', TIP_BODY]]) {
  test(`S1 a (${kind}) · the earlier row's intent is cancelled at the provider first, the fact recorded, then a new row and the sheet`, async () => {
    const r = await run({ body, answer: refuses(rpc), rows: UNFUNDED_EARLIER, cancel: intentAnswer('canceled', 0) });
    assert.equal(r.status, 200);
    assert.deepEqual(r.json, SHEET_NEW, 'the new row\'s sheet');
    assert.deepEqual(trail(r.calls), [
      `POST db/rest/v1/rpc/${rpc}`,
      'GET db/rest/v1/payments?id=eq.pay-0&payer_id=eq.user-1&select=provider_ref,status',
      'POST stripe/v1/payment_intents/pi_earlier/cancel',
      'POST db/rest/v1/payment_events',
      'POST db/rest/v1/rpc/apply_payment_event',
      'POST db/rest/v1/rpc/record_intent_cancel',
      `POST db/rest/v1/rpc/${rpc}`,
      'POST db/rest/v1/rpc/get_payment_customer',
      'POST stripe/v1/payment_intents',
      'POST db/rest/v1/rpc/attach_provider_ref',
      'GET db/rest/v1/payments?id=eq.pay-1&select=status',
      'POST stripe/v1/ephemeral_keys',
    ], 'Stripe first, then the fact, the stamp, and only then a new row');
    assert.equal(r.calls[1].headers.Authorization, undefined, 'the row is read with the service headers, never the caller\'s token');
    assert.equal(new URLSearchParams(r.calls[2].body).get('cancellation_reason'), 'abandoned', 'the drain\'s own reason');
    const [fact] = facts(r.calls);
    assert.equal(fact.id, 'process-settlements:reread:pi_earlier:canceled:0', 'the drain\'s fact id: one fact for both writers');
    assert.equal(fact.type, 'payment_intent.canceled');
    assert.equal(fact.payload.data.object.id, 'pi_earlier');
    assert.deepEqual(JSON.parse(r.calls[4].body), { p_event_id: fact.id }, 'applied through apply_payment_event');
    assert.deepEqual(stamps(r.calls), [{ p_payment_id: 'pay-0', p_final: true }]);
  });

  test(`S1 b (${kind}) · the earlier unfunded row's intent already succeeded: the fact is recorded and that row is the answer`, async () => {
    // S1b: the row is read again after the fact, which held it.
    let n = 0;
    const rows = () => Response.json([{ provider_ref: 'pi_earlier', status: n++ === 0 ? 'unfunded' : 'held' }]);
    const r = await run({
      body, answer: refuses(rpc), rows,
      cancel: () => Response.json({ error: { type: 'invalid_request_error', code: 'payment_intent_unexpected_state' } }, { status: 400 }),
      earlier: async () => Response.json({ ...(await intentAnswer('succeeded', 5375)().json()), latest_charge: 'ch_earlier' }),
    });
    assert.equal(r.status, 200);
    assert.deepEqual(r.json, { paymentId: 'pay-0', confirmed: true }, 'the earlier row\'s id, the saved-card path\'s answer');
    assert.equal(begins(r.calls, rpc).length, 1, 'no second begin');
    assert.deepEqual(facts(r.calls).map((f) => `${f.type} ${f.id}`), ['payment_intent.succeeded process-settlements:reread:pi_earlier:succeeded:5375']);
    assert.equal(facts(r.calls)[0].payload.data.object.amount_received, 5375, 'the amount read back rides the fact');
    // S1 meets S2: the charge read back rides the fact too, so apply_payment_event records charge_ref (20261128010000).
    assert.equal(facts(r.calls)[0].payload.data.object.latest_charge, 'ch_earlier', 'the charge read back rides the fact');
    assert.equal(stamps(r.calls).length, 0, 'a success is no cancel');
    assert.equal(creates(r.calls).length, 0, 'no new intent');
    assert.equal(ephemerals(r.calls).length, 0, 'no ephemeral key');
  });

  test(`S1 b2 (${kind}) · a VOIDED earlier row whose intent succeeded: its refund is queued by the fact, then the new row`, async () => {
    const r = await run({
      body, answer: refuses(rpc), rows: [{ provider_ref: 'pi_earlier', status: 'voided' }],
      cancel: () => Response.json({ error: { code: 'payment_intent_unexpected_state' } }, { status: 400 }),
      earlier: intentAnswer('succeeded', 5375),
    });
    assert.deepEqual(r.json, SHEET_NEW);
    assert.equal(begins(r.calls, rpc).length, 2);
    assert.deepEqual(facts(r.calls).map((f) => f.type), ['payment_intent.succeeded']);
  });

  // S1b (Gemini 4.2): the refusal's own sentence, not "the provider is unavailable"; processing is test j.
  test(`S1 c (${kind}) · an answer that proves nothing: 502, nothing recorded, nothing begun again, no intent`, async () => {
    const cases = [
      ['cancel 503, read 503', { cancel: fails(503), earlier: fails(503) }],
      ['cancel 429, read 429', { cancel: fails(429), earlier: fails(429) }],
      ['read 404', { earlier: fails(404) }],
      ['read 403', { earlier: fails(403) }],
      ['read 401', { earlier: fails(401) }],
      ['read 400', { earlier: fails(400) }],
      ['a cut 200', { earlier: () => new Response('{"object":"payment_int', { status: 200 }) }],
      ['another intent', { earlier: intentAnswer('canceled', 0, 'pi_other') }],
      ['another intent processing', { earlier: intentAnswer('processing', 0, 'pi_other') }],
      ['open', { earlier: intentAnswer('requires_payment_method', 0) }],
      ['canceled with money received', { earlier: intentAnswer('canceled', 100) }],
      ['the row read is refused (403)', { rows: fails(403) }],
      ['the row read finds nothing', { rows: [] }],
      ['the fact is not applied', { cancel: intentAnswer('canceled', 0), apply: () => Response.json({ ok: false, payment_id: null }) }],
      ['the fact is not stored', { cancel: intentAnswer('canceled', 0), store: () => new Response('down', { status: 500 }) }],
      ['the stamp fails', { cancel: intentAnswer('canceled', 0), stamp: () => new Response('down', { status: 500 }) }],
    ];
    for (const [why, given] of cases) {
      const refused = refuses(rpc);
      const answer = (c) => {
        if (given.apply && c.url.endsWith('/rpc/apply_payment_event')) return given.apply();
        if (given.store && c.url.endsWith('/rest/v1/payment_events')) return given.store();
        if (given.stamp && c.url.endsWith('/rpc/record_intent_cancel')) return given.stamp();
        return refused(c);
      };
      const r = await run({ body, answer, rows: given.rows ?? UNFUNDED_EARLIER, cancel: given.cancel, earlier: given.earlier });
      assert.equal(r.status, 502, `${why}: 502`);
      assert.deepEqual(r.json, { error: EARLIER_OPEN.message, ambiguous: false }, `${why}: the refusal's own sentence; nothing was charged`);
      assert.equal(begins(r.calls, rpc).length, 1, `${why}: never begun again`);
      assert.equal(creates(r.calls).length, 0, `${why}: no new intent`);
      if (!given.apply && !given.store && !given.stamp) assert.equal(facts(r.calls).length, 0, `${why}: nothing recorded`);
    }
  });

  // S1b (Gemini 4.3): three begins at most, so two earlier rows end in one tap (test k).
  test(`S1 c2 (${kind}) · the cancel or the read throws: 500, never begun again; a refusal on the third round: 502, no fourth begin`, async () => {
    const thrown = await run({ body, answer: refuses(rpc), rows: UNFUNDED_EARLIER, cancel: throws });
    assert.equal(thrown.status, 500);
    assert.deepEqual(thrown.json, { error: 'Could not start this payment.', ambiguous: false });
    assert.equal(begins(thrown.calls, rpc).length, 1);
    const again = await run({ body, answer: refuses(rpc, { always: true }), rows: UNFUNDED_EARLIER, cancel: intentAnswer('canceled', 0) });
    assert.equal(again.status, 502);
    assert.deepEqual(again.json, { error: EARLIER_OPEN.message, ambiguous: false });
    assert.equal(begins(again.calls, rpc).length, 3, 'two more rounds at most');
    assert.equal(creates(again.calls).length, 0);
  });

  // ------------------------------------------------------------ S1b: the Gemini review of S1 (2026-11-28)
  test(`S1b h (${kind}, Gemini 3) · voided while the provider answered: a success is read on the row as it is now, never "confirmed"`, async () => {
    let n = 0;
    const rows = () => Response.json([{ provider_ref: 'pi_earlier', status: n++ === 0 ? 'unfunded' : 'voided' }]);
    const r = await run({
      body, answer: refuses(rpc), rows,
      cancel: () => Response.json({ error: { code: 'payment_intent_unexpected_state' } }, { status: 400 }),
      earlier: intentAnswer('succeeded', 5375),
    });
    assert.deepEqual(r.json, SHEET_NEW, 'the voided row\'s refund is the fact\'s; the database is asked again');
    assert.equal(begins(r.calls, rpc).length, 2);
    assert.deepEqual(facts(r.calls).map((f) => f.type), ['payment_intent.succeeded']);
  });

  test(`S1b i (${kind}, Gemini 3) · already held when first read: the success is that row's, never a second begin`, async () => {
    const r = await run({
      body, answer: refuses(rpc), rows: [{ provider_ref: 'pi_earlier', status: 'held' }],
      cancel: () => Response.json({ error: { code: 'payment_intent_unexpected_state' } }, { status: 400 }),
      earlier: intentAnswer('succeeded', 5375),
    });
    assert.equal(r.status, 200);
    assert.deepEqual(r.json, { paymentId: 'pay-0', confirmed: true });
    assert.equal(begins(r.calls, rpc).length, 1, 'no second begin');
  });

  test(`S1b j (${kind}, Gemini 4.1) · an earlier intent the provider is still settling: that row is the answer, nothing recorded`, async () => {
    for (const status of ['processing', 'requires_capture']) {
      const r = await run({
        body, answer: refuses(rpc), rows: UNFUNDED_EARLIER,
        cancel: () => Response.json({ error: { code: 'payment_intent_unexpected_state' } }, { status: 400 }),
        earlier: intentAnswer(status, 0),
      });
      assert.equal(r.status, 200, `${status}: 200`);
      assert.deepEqual(r.json, { paymentId: 'pay-0', confirmed: true }, `${status}: the existing answer; the app watches the ledger`);
      assert.equal(begins(r.calls, rpc).length, 1, `${status}: no second begin`);
      assert.equal(facts(r.calls).length + stamps(r.calls).length, 0, `${status}: nothing recorded, nothing stamped`);
      assert.equal(creates(r.calls).length, 0, `${status}: no new intent`);
    }
    let n = 0;
    const voided = await run({
      body, answer: refuses(rpc), rows: () => Response.json([{ provider_ref: 'pi_earlier', status: n++ === 0 ? 'unfunded' : 'voided' }]),
      earlier: intentAnswer('processing', 0),
    });
    assert.deepEqual(voided.json, { error: EARLIER_OPEN.message, ambiguous: false }, 'a row voided meanwhile is no answer');
  });
}

test('S1b k (Gemini 4.3) · two earlier rows refused in turn: both are ended, then the new row', async () => {
  let n = 0;
  const answer = (c) => {
    if (c.url.endsWith('/rest/v1/rpc/begin_job_payment')) {
      n += 1;
      return n <= 2 ? Response.json({ ...EARLIER_OPEN, details: `pay-0${n}` }, { status: 400 }) : Response.json(PAYMENT);
    }
    if (c.url.startsWith(`${ENV.SUPABASE_URL}/rest/v1/payments?`) && c.url.includes('payer_id')) {
      return Response.json([{ provider_ref: `pi_${new URL(c.url).searchParams.get('id').slice(3)}`, status: 'voided' }]);
    }
    if (c.url.endsWith('/cancel')) return intentAnswer('canceled', 0, c.url.split('/').at(-2))();
    if (c.url.endsWith('/rpc/apply_payment_event')) {
      return Response.json({ ok: true, payment_id: JSON.parse(c.body).p_event_id.split(':')[2].slice(3) });
    }
    return undefined;
  };
  const r = await run({ answer });
  assert.equal(r.status, 200);
  assert.deepEqual(r.json, SHEET_NEW);
  assert.equal(begins(r.calls, 'begin_job_payment').length, 3);
  assert.deepEqual(stamps(r.calls), [{ p_payment_id: 'pay-01', p_final: true }, { p_payment_id: 'pay-02', p_final: true }]);
});

test('S1b l (Gemini 5) · saved card: an intent the provider cancelled after step 1 is never confirmed; 502, nothing charged', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  let n = 0;
  const stored = () => intentAnswer(n++ === 0 ? 'requires_payment_method' : 'canceled', 0, 'pi_stored')();
  const r = await run({ payment, body: { jobId: 'job-1', useSavedCard: true, paymentMethodId: 'pm_saved' }, stored });
  assert.equal(r.status, 502);
  assert.deepEqual(r.json, { error: 'The payment provider is unavailable right now.', ambiguous: false });
  assert.equal(r.calls.filter((c) => c.url.endsWith('/confirm')).length, 0, 'no confirm call');
  assert.equal(r.calls.filter((c) => c.url.endsWith('/rpc/enqueue_payment_declined')).length, 0, 'no declined push');
});

test('S1b m (Gemini 8) · a resumed intent read as cancelled is ended from that read: no cancel call, no second read', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  const fresh = { id: 'pay-2', charge_amount_cents: 5375, provider_ref: null };
  let n = 0;
  const answer = (c) => (c.url.endsWith('/rest/v1/rpc/begin_job_payment') ? Response.json(n++ === 0 ? payment : fresh) : undefined);
  const r = await run({ payment, answer, appliedTo: 'pay-1', rows: [{ provider_ref: 'pi_stored', status: 'unfunded' }], stored: intentAnswer('canceled', 0, 'pi_stored') });
  assert.equal(r.status, 200);
  assert.equal(r.calls.filter((c) => c.url === `${STRIPE}/v1/payment_intents/pi_stored/cancel`).length, 0, 'no cancel call');
  assert.equal(reads(r.calls, 'pi_stored').length, 1, 'the one read');
  assert.deepEqual(stamps(r.calls), [{ p_payment_id: 'pay-1', p_final: true }]);
});

test('S1 d (tip) · the earlier tip row is read by its id and the verified caller only, never by the body', async () => {
  const r = await run({ body: { ...TIP_BODY, payerId: 'someone-else' }, answer: refuses('begin_tip_payment'), rows: UNFUNDED_EARLIER, cancel: intentAnswer('canceled', 0) });
  const read = new URL(r.calls[1].url);
  assert.equal(read.searchParams.get('id'), 'eq.pay-0', 'the row the database named');
  assert.equal(read.searchParams.get('payer_id'), 'eq.user-1', 'the verified caller');
});

test('S1 e (P1-12) · a resumed row whose intent the provider cancelled: the fact is recorded and a new row gets the sheet, never the dead secret', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  const fresh = { id: 'pay-2', charge_amount_cents: 5375, provider_ref: null };
  let n = 0;
  const answer = (c) => (c.url.endsWith('/rest/v1/rpc/begin_job_payment') ? Response.json(n++ === 0 ? payment : fresh) : undefined);
  const r = await run({
    payment, answer, appliedTo: 'pay-1',
    rows: [{ provider_ref: 'pi_stored', status: 'unfunded' }],
    stored: intentAnswer('canceled', 0, 'pi_stored'),
  });
  assert.equal(r.status, 200);
  assert.deepEqual(r.json, { paymentId: 'pay-2', customerId: 'cus_test', clientSecret: 'pi_new_secret', ephemeralKeySecret: 'ek_test' });
  assert.deepEqual(facts(r.calls).map((f) => `${f.type} ${f.id}`), ['payment_intent.canceled process-settlements:reread:pi_stored:canceled:0']);
  assert.deepEqual(stamps(r.calls), [{ p_payment_id: 'pay-1', p_final: true }]);
  assert.equal(begins(r.calls, 'begin_job_payment').length, 2);
  assert.equal(creates(r.calls)[0].headers['Idempotency-Key'], 'brazos-intent-pay-2', 'the new row\'s own intent');
});

test('S1 e2 (P1-12) · a resumed cancelled intent that cannot be ended: 502, never the dead secret', async () => {
  const payment = { ...PAYMENT, provider_ref: 'pi_stored' };
  const r = await run({ payment, rows: fails(503), stored: intentAnswer('canceled', 0, 'pi_stored') });
  assert.equal(r.status, 502);
  assert.deepEqual(r.json, { error: 'The payment provider is unavailable right now.', ambiguous: false });
  assert.equal(ephemerals(r.calls).length, 0);
});

// ---------------------------------------------------------------- SM-04: a refusal before any charge says so

const SAVED = { jobId: 'job-1', useSavedCard: true, paymentMethodId: 'pm_saved' };
const UNAVAILABLE = 'The payment provider is unavailable right now.';

test('SM-04 · every answer of 500 or more before the confirm call carries ambiguous: false, with its status and type', async () => {
  const cases = [
    ['the card read answers 503', SAVED, (c) => (c.url.includes('/v1/payment_methods/') ? new Response('{}', { status: 503 }) : undefined), 502, { error: UNAVAILABLE }],
    ['the customer read fails (thrown, the catch)', SAVED, (c) => (c.url.endsWith('/rpc/get_payment_customer') ? new Response('down', { status: 500 }) : undefined), 500, { error: 'Could not start this payment.' }],
    ['begin_job_payment answers 500', SAVED, (c) => (c.url.endsWith('/rpc/begin_job_payment') ? Response.json({ message: 'boom' }, { status: 500 }) : undefined), 500, { error: 'boom' }],
    ['the intent create fails (sheet path)', { jobId: 'job-1' }, (c) => (c.url === `${STRIPE}/v1/payment_intents` ? Response.json({}, { status: 500 }) : undefined), 502, { error: UNAVAILABLE }],
    ['the intent read before the confirm throws', SAVED, (c) => (c.method === 'GET' && c.url === `${STRIPE}/v1/payment_intents/pi_new` ? (() => { throw new TypeError('fetch failed'); })() : undefined), 500, { error: 'Could not start this payment.' }],
  ];
  for (const [why, body, answer, status, sent] of cases) {
    const r = await run({ body, answer });
    assert.equal(r.status, status, `${why}: the status is kept`);
    assert.equal(r.type, 'application/json', `${why}: the type is kept`);
    assert.deepEqual(r.json, { ...sent, ambiguous: false }, `${why}: nothing was charged`);
    assert.equal(r.calls.filter((c) => c.url.endsWith('/confirm')).length, 0, `${why}: no confirm call`);
  }
});

test('SM-04 (controls) · a 4xx gets no field; at the confirm call nothing changes', async () => {
  const refused = await run({ body: SAVED, answer: (c) => (c.url.endsWith('/rpc/begin_job_payment') ? Response.json({ message: 'Job not found' }, { status: 400 }) : undefined) });
  assert.equal(refused.status, 400);
  assert.deepEqual(refused.json, { error: 'Job not found' });
  const gone = await run({ body: SAVED, answer: (c) => (c.url.includes('/v1/payment_methods/') ? Response.json({}, { status: 404 }) : undefined) });
  assert.deepEqual(gone.json, { error: 'That card is no longer saved. Protect the payment in Checkout.', code: 'no_saved_card' });
  // The confirm call throws: no answer is known, so no `ambiguous` (the app reads a 500 without it as unknown).
  const thrown = await run({ body: SAVED, answer: (c) => (c.url.endsWith('/confirm') ? (() => { throw new TypeError('fetch failed'); })() : undefined) });
  assert.equal(thrown.status, 500);
  assert.deepEqual(thrown.json, { error: 'Could not start this payment.' });
  // The confirm call answers 5xx: ambiguous: true, as before.
  const failed = await run({ body: SAVED, answer: (c) => (c.url.endsWith('/confirm') ? Response.json({ error: { type: 'api_error' } }, { status: 500 }) : undefined) });
  assert.equal(failed.status, 502);
  assert.deepEqual(failed.json, { error: UNAVAILABLE, ambiguous: true });
});

test('S1 f (P1-10) · a confirm answered 2xx that is neither a success nor a decline (a cut body, an odd status): unknown, never "failed"', async () => {
  for (const [why, reply] of [
    ['a cut 200', () => new Response('{"status":"succ', { status: 200 })],
    ['an unfamiliar status', () => Response.json({ status: 'requires_confirmation' })],
  ]) {
    const r = await run({ body: SAVED, answer: (c) => (c.url.endsWith('/confirm') ? reply() : undefined) });
    assert.equal(r.status, 502, `${why}: 502`);
    assert.deepEqual(r.json, { error: UNAVAILABLE, ambiguous: true }, `${why}: the app watches the ledger instead of offering another card`);
    assert.equal(r.calls.filter((c) => c.url.endsWith('/rpc/enqueue_payment_declined')).length, 0, `${why}: no declined push`);
  }
});

test('S1 g (R2) · the row was voided while its new intent was being made (another phone replaced it): no secret, no confirm, 502', async () => {
  for (const [why, live] of [
    ['voided meanwhile', 'voided'],
    ['the read-back is refused', () => new Response('down', { status: 503 })],
    ['the read-back finds nothing', () => Response.json([])],
  ]) {
    for (const body of [{ jobId: 'job-1' }, SAVED, { jobId: 'job-1', tipAmountCents: 900 }]) {
      const r = await run({ body, live });
      const label = `${why}, ${body.useSavedCard ? 'saved card' : body.tipAmountCents ? 'tip' : 'sheet'}`;
      assert.equal(r.status, 502, `${label}: 502`);
      assert.deepEqual(r.json, { error: UNAVAILABLE, ambiguous: false }, `${label}: nothing was charged`);
      assert.equal(attaches(r.calls).length, 1, `${label}: attached (the drain cancels it: intents_to_cancel offers the voided row)`);
      assert.equal(ephemerals(r.calls).length, 0, `${label}: no ephemeral key, so no sheet`);
      assert.equal(r.calls.filter((c) => c.url.endsWith('/confirm')).length, 0, `${label}: never confirmed`);
    }
  }
});
