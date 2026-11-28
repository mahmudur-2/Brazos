import assert from 'node:assert/strict';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

/**
 * R6a — the customer money path on Stripe, the client half.
 *
 * What must stay true:
 *   1. (Lean D4: the three-way resolver is gone with the sandbox mode; the
 *      two-way, fail-closed rule is tests/paymentsDisabled.test.mjs.)
 *   2. The poll classifier, the checkout-response validator, the invoke-error
 *      extractor and the sheet-outcome rule are pure and EXECUTED here (D24):
 *      every payment status classifies, every malformed payload is refused,
 *      every status code create-payment returns yields a sentence a user can
 *      read, and the raw "non-2xx" sentence never survives.
 *   3. '@stripe/stripe-react-native' is named in exactly ONE file of the app
 *      source tree — lib/payments/stripe.ts — and there only inside the caught
 *      loader; no StripeProvider exists anywhere. The tests/haptics.test.mjs
 *      counting-assertion shape: the sweep fails on zero as loudly as on two.
 */

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (rel) => readFileSync(join(root, rel), 'utf8');
const stripComments = (source) =>
  source.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/[^\n]*/g, '');
const flatten = (source) => stripComments(source).replace(/\s+/g, ' ');

const rules = await import(pathToFileURL(join(root, 'lib/payments/stripeRules.ts')).href);
const {
  CHECKOUT_POLL_INTERVAL_MS,
  CHECKOUT_POLL_TIMEOUT_MS,
  CHECKOUT_RESPONSE_MALFORMED,
  INVOKE_ERROR_RAW,
  INVOKE_RELAY_DOWN,
  INVOKE_UNREACHABLE,
  SHEET_CANCELED_CODE,
  SHEET_FAILED_FALLBACK,
  classifyCheckoutPoll,
  classifySheetError,
  extractInvokeError,
  fallbackSentenceForStatus,
  serverErrorSentence,
  validateCheckoutResponse,
} = rules;

// ---------------------------------------------------------------------------
// 2. The poll classifier (D7)
// ---------------------------------------------------------------------------

const EVERY_STATUS = [
  'unfunded',
  'authorized',
  'held',
  'released',
  'paid_out',
  'failed',
  'voided',
  'refunded',
  'partially_refunded',
  'pending', // the legacy pre-repo label nothing writes
  'not-a-real-state',
];

test('D7 · the poll classifies every payment status, and only held is success', () => {
  let asserted = 0;
  for (const status of EVERY_STATUS) {
    for (const seen of [true, false]) {
      const state = classifyCheckoutPoll({ status, seen });
      if (status === 'held') assert.equal(state, 'held');
      else if (status === 'failed' || status === 'voided') assert.equal(state, 'gone');
      else assert.equal(state, 'pending', `${status} must keep polling (seen=${seen})`);
      asserted++;
    }
  }
  assert.equal(asserted, EVERY_STATUS.length * 2, 'the whole matrix genuinely ran');
});

test('D7 · a row that was seen and is now null is the failed/voided signal; never-seen null is pending', () => {
  assert.equal(classifyCheckoutPoll({ status: null, seen: true }), 'gone');
  assert.equal(classifyCheckoutPoll({ status: undefined, seen: true }), 'gone');
  assert.equal(classifyCheckoutPoll({ status: null, seen: false }), 'pending');
  assert.equal(classifyCheckoutPoll({ status: undefined, seen: false }), 'pending');
});

test('D7 · the poll runs every 2 seconds for up to 30 seconds', () => {
  assert.equal(CHECKOUT_POLL_INTERVAL_MS, 2_000);
  assert.equal(CHECKOUT_POLL_TIMEOUT_MS, 30_000);
});

// ---------------------------------------------------------------------------
// 3. The checkout-response validator (D4)
// ---------------------------------------------------------------------------

const GOOD = {
  paymentId: '3d2f0b0a-9c1e-4f2b-8a7d-1234567890ab',
  clientSecret: 'pi_123_secret_456',
  customerId: 'cus_123',
  ephemeralKeySecret: 'ek_test_789',
};

test('D4 · one good payload yields exactly the four strings', () => {
  const result = validateCheckoutResponse({ ...GOOD, extra: 'ignored' });
  assert.equal(result.error, null);
  assert.deepEqual(result.data, GOOD);
});

test('D4 · four malformed payloads are refused with the one honest sentence', () => {
  const malformed = [
    ['a missing key', { paymentId: GOOD.paymentId, clientSecret: GOOD.clientSecret, customerId: GOOD.customerId }],
    ['an empty string', { ...GOOD, ephemeralKeySecret: '   ' }],
    ['a non-string value', { ...GOOD, paymentId: 42 }],
    ['not an object at all', 'ok'],
  ];
  let refused = 0;
  for (const [label, payload] of malformed) {
    const result = validateCheckoutResponse(payload);
    assert.equal(result.data, null, `${label} must not yield a session`);
    assert.equal(result.error.message, CHECKOUT_RESPONSE_MALFORMED, `${label} must carry the sentence`);
    refused++;
  }
  assert.equal(refused, 4);
  assert.match(CHECKOUT_RESPONSE_MALFORMED, /Nothing was charged/);
  // null and an array are refused the same way.
  assert.equal(validateCheckoutResponse(null).data, null);
  assert.equal(validateCheckoutResponse([GOOD]).data, null);
});

test('R3-1 · the job path passes { paymentId, confirmed: true } on; without the flag it reads as validateCheckoutResponse', () => {
  const { readJobCheckoutResponse } = rules;
  // With the flag: the settled intent, no sheet strings needed.
  assert.deepEqual(readJobCheckoutResponse({ paymentId: 'pay-1', confirmed: true }), { data: { paymentId: 'pay-1', confirmed: true }, error: null });
  // With the flag but no usable paymentId: refused.
  for (const payload of [{ confirmed: true }, { paymentId: '  ', confirmed: true }, { paymentId: 7, confirmed: true }]) {
    assert.deepEqual(readJobCheckoutResponse(payload), { data: null, error: { message: CHECKOUT_RESPONSE_MALFORMED } }, JSON.stringify(payload));
  }
  // Without the flag (absent, false, a string): exactly the strict reading.
  for (const payload of [GOOD, { ...GOOD, confirmed: false }, { ...GOOD, confirmed: 'true' }, { paymentId: 'pay-1' }, { paymentId: 'pay-1', confirmed: 'true' }, null, [GOOD], 'ok']) {
    assert.deepEqual(readJobCheckoutResponse(payload), validateCheckoutResponse(payload), JSON.stringify(payload));
  }
  assert.deepEqual(readJobCheckoutResponse(GOOD).data, GOOD);
  assert.equal(readJobCheckoutResponse({ paymentId: 'pay-1' }).error.message, CHECKOUT_RESPONSE_MALFORMED);
});

test('[static] R3-1, SM-03 · the job path and the tip path read the flag with the one reader', () => {
  const code = stripComments(read('lib/payments/stripe.ts'));
  assert.match(code, /\{ data: null, error: \{ message: userMessage\(message\) \} \};\s*\}\s*return readJobCheckoutResponse\(invoked\.data\);\s*\}/);
  assert.doesNotMatch(code, /validateCheckoutResponse/, 'no second reader');
});

test('SM-03 (c) · earlierTipNotice: the confirmed row\'s amount, never the picked one; the same amount or no row says nothing', () => {
  const fmt = (cents) => `$${(cents / 100).toFixed(2)}`;
  assert.deepEqual(rules.earlierTipNotice(500, 900, fmt), {
    title: 'Earlier Tip in Progress',
    message: 'Your earlier $5.00 tip is already going through, so no new tip was charged.',
  });
  assert.equal(rules.earlierTipNotice(900, 900, fmt), null);
  assert.equal(rules.earlierTipNotice(null, 900, fmt), null);
  assert.equal(rules.earlierTipNotice(undefined, 900, fmt), null);
  // The screen: a confirmed answer reads the row, may alert with formatBudget, then polls; no dialog, no sheet.
  const screen = stripComments(read('screens/ReviewAndTipScreen.tsx'));
  assert.match(
    screen,
    /if \('confirmed' in session\.data\) \{\s*const \{ data: row \} = await fetchJobTip\(job\.id\);\s*if \(!activeRef\.current\) return;\s*if \(row\) setTip\(row\);\s*const earlier = earlierTipNotice\(row\?\.amount_cents, tipCents, formatBudget\);\s*if \(earlier\) await alertAsync\(earlier\.title, earlier\.message\);\s*if \(!activeRef\.current\) return;\s*await confirmCardTip\(session\.data\.paymentId\);\s*return;\s*\}\s*tipSessionRef\.current = session\.data;/
  );
  assert.match(screen, /tip is started but not confirmed\. Finish it below, or choose another amount\./);
  assert.doesNotMatch(screen, /started but not sent/);
});

// ---------------------------------------------------------------------------
// 4. The invoke-error extractor (D6)
// ---------------------------------------------------------------------------

/** A FunctionsHttpError as supabase-js hands it back: context is the Response. */
const httpError = (status) => ({
  name: 'FunctionsHttpError',
  message: INVOKE_ERROR_RAW,
  context: { status, ok: false },
});

test('D6 · the server’s own sentence is shown as written for 400/401/409/502/500', () => {
  const table = [
    [400, 'Payments are paused right now. Nothing was charged.'],
    [400, 'Accept an offer before protecting a payment.'],
    [400, 'Job not found'],
    [400, 'Malformed request.'],
    [401, 'Sign in to protect a payment.'],
    [409, 'This payment has no amount to charge yet.'],
    [502, 'The payment provider is unavailable right now.'],
    [500, 'Could not start this payment.'],
  ];
  for (const [status, sentence] of table) {
    const { status: seen, message } = extractInvokeError(httpError(status), JSON.stringify({ error: sentence }));
    assert.equal(seen, status);
    assert.equal(message, sentence, `${status} must surface the server sentence verbatim`);
    assert.notEqual(message, INVOKE_ERROR_RAW);
  }
  // An already-parsed body is accepted too.
  assert.equal(extractInvokeError(httpError(400), { error: 'Job not found' }).message, 'Job not found');
});

test('D6 · a malformed context or body falls back per status, never to the raw non-2xx sentence', () => {
  const cases = [
    ['no body', httpError(502), null],
    ['a body that is not JSON', httpError(409), '<html>Bad Gateway</html>'],
    ['a JSON body without error', httpError(401), JSON.stringify({ ok: false })],
    ['an empty error string', httpError(400), JSON.stringify({ error: '   ' })],
    ['a context with no status', { name: 'FunctionsHttpError', message: INVOKE_ERROR_RAW, context: {} }, null],
    ['a null context', { name: 'FunctionsHttpError', message: INVOKE_ERROR_RAW, context: null }, 'x'],
    ['no error object at all', null, null],
    ['a bare string error', 'boom', null],
  ];
  for (const [label, error, body] of cases) {
    const { message } = extractInvokeError(error, body);
    assert.ok(message && typeof message === 'string', `${label} must yield a sentence`);
    assert.notEqual(message, INVOKE_ERROR_RAW, `${label} must not leak the raw sentence`);
    assert.doesNotMatch(message, /non-2xx|Edge Function/i, `${label} must read as prose`);
  }
  assert.equal(extractInvokeError(httpError(401), null).message, fallbackSentenceForStatus(401));
  assert.equal(extractInvokeError(httpError(409), null).message, fallbackSentenceForStatus(409));
  assert.equal(extractInvokeError(httpError(502), null).message, fallbackSentenceForStatus(502));
  assert.equal(extractInvokeError(httpError(500), null).message, fallbackSentenceForStatus(500));
  assert.equal(extractInvokeError(httpError(400), null).message, fallbackSentenceForStatus(400));
  // The fallbacks are plain, distinct sentences and never claim a charge.
  const fallbacks = [400, 401, 409, 502, 500].map(fallbackSentenceForStatus);
  assert.equal(new Set(fallbacks).size, 5);
  // "Nothing was charged" is the honest negation; an affirmed charge or "paid" is not.
  for (const sentence of fallbacks) assert.doesNotMatch(sentence, /\bpaid\b|(?<!nothing )was charged/i);
});

test('D6 · a network failure and a relay failure get their own plain sentences', () => {
  assert.equal(extractInvokeError({ name: 'FunctionsFetchError', context: new TypeError('fetch failed') }, null).message, INVOKE_UNREACHABLE);
  assert.equal(extractInvokeError({ name: 'FunctionsRelayError', context: { status: 500 } }, null).message, INVOKE_RELAY_DOWN);
  assert.equal(serverErrorSentence('{"error":"Job not found"}'), 'Job not found');
  assert.equal(serverErrorSentence('{"error":""}'), null);
  assert.equal(serverErrorSentence('not json'), null);
  assert.equal(serverErrorSentence(null), null);
});

// ---------------------------------------------------------------------------
// 5. The sheet outcome (D5)
// ---------------------------------------------------------------------------

test('D5 · a dismissed sheet is not an error; anything else fails with the provider’s sentence', () => {
  assert.equal(SHEET_CANCELED_CODE, 'Canceled');
  assert.deepEqual(classifySheetError({ code: 'Canceled', message: 'The payment has been canceled' }), { outcome: 'dismissed' });
  assert.deepEqual(
    classifySheetError({ code: 'Failed', message: 'Your card was declined.', localizedMessage: 'Your card was declined.' }),
    { outcome: 'failed', message: 'Your card was declined.' }
  );
  assert.deepEqual(classifySheetError({ code: 'Timeout', message: '' }), { outcome: 'failed', message: SHEET_FAILED_FALLBACK });
  assert.deepEqual(classifySheetError(null), { outcome: 'failed', message: SHEET_FAILED_FALLBACK });
  assert.doesNotMatch(SHEET_FAILED_FALLBACK, /nothing was (taken|charged)/i, 'A2 (P8-10): a shown sheet may have charged');
});

// ---------------------------------------------------------------------------
// 6. The boundary is a boundary tree-wide (D2) — the haptics fence shape
// ---------------------------------------------------------------------------

const SCAN_DIRS = ['components', 'hooks', 'lib', 'modes', 'navigation', 'screens', 'ui'];
const ROOT_FILES = ['App.tsx', 'index.ts'];
const BOUNDARY = 'lib/payments/stripe.ts';
const PACKAGE = '@stripe/stripe-react-native';
// Legitimately name the package and are NOT app source: excluded from the sweep.
const EXCLUDED = ['app.config.ts', 'package.json', 'package-lock.json', 'node_modules'];

function* walk(dir) {
  for (const entry of readdirSync(join(root, dir))) {
    const rel = `${dir}/${entry}`;
    if (statSync(join(root, rel)).isDirectory()) yield* walk(rel);
    else if (/\.tsx?$/.test(entry)) yield rel;
  }
}

test('[static] lib/payments/stripe.ts is the only app-source file that names the card SDK, inside a caught require', () => {
  const files = [...ROOT_FILES];
  for (const dir of SCAN_DIRS) files.push(...walk(dir));
  assert.ok(files.length > 100, `the sweep must enumerate the tree (saw ${files.length})`);
  assert.ok(files.includes(BOUNDARY), 'the boundary itself must be inside the swept tree');
  for (const excluded of EXCLUDED) {
    assert.ok(
      !files.some((file) => file === excluded || file.startsWith(`${excluded}/`)),
      `${excluded} legitimately names the package and must not be swept`
    );
  }

  const offenders = [];
  const providers = [];
  let boundaryHits = 0;
  for (const file of files) {
    const code = stripComments(read(file));
    const hits = (code.match(/@stripe\/stripe-react-native/g) ?? []).length;
    if (file === BOUNDARY) boundaryHits = hits;
    else if (hits > 0) offenders.push(file);
    if (/StripeProvider/.test(code)) providers.push(file);
  }
  assert.deepEqual(offenders, [], 'the card SDK must be reached through lib/payments/stripe.ts, never imported directly');
  assert.deepEqual(providers, [], 'no <StripeProvider> anywhere — it would be a static import');
  // Exactly once: zero means the boundary loads nothing, two means a second path.
  assert.equal(boundaryHits, 1, `${BOUNDARY} must name the package exactly once (saw ${boundaryHits})`);

  const boundary = stripComments(read(BOUNDARY));
  const flat = flatten(read(BOUNDARY));
  assert.doesNotMatch(boundary, /import[^;]*from '@stripe\/stripe-react-native'/, 'never a static import');
  assert.match(boundary, /require\('@stripe\/stripe-react-native'\)/, 'the one mention is the caught require');
  // The require sits inside load()'s try, and load() has exactly one call site,
  // resolved once at module scope.
  assert.match(flat, /function load\(\): StripeModule \| null \{ try \{ const vendor = require\('@stripe\/stripe-react-native'\)/);
  assert.match(flat, /\} catch \{ return null; \} \}/);
  const loadCalls = [...boundary.matchAll(/(?<!function )\bload\(\)/g)];
  assert.equal(loadCalls.length, 1, 'load() must have exactly one call site');
  assert.match(flat, /const stripe: StripeModule \| null = load\(\);/);
  // D2: initialisation is lazy, once, with the merchant identifier; D8: the
  // sheet carries no applePay parameter and is initialised as Brazos.
  assert.match(boundary, /merchantIdentifier: STRIPE_MERCHANT_IDENTIFIER/);
  assert.match(boundary, /STRIPE_MERCHANT_IDENTIFIER = 'merchant\.app\.brazos\.mobile'/);
  assert.match(boundary, /STRIPE_MERCHANT_DISPLAY_NAME = 'Brazos'/);
  assert.doesNotMatch(boundary, /applePay/);
  // D4: the unavailable sentence names the fix, never a spinner or a crash.
  assert.match(boundary, /can’t take card payments yet\. Update the app/);
});

test('[static] the pure rules modules carry no runtime import, and the boundary imports its rules', () => {
  const pure = stripComments(read('lib/payments/stripeRules.ts'));
  assert.doesNotMatch(pure, /^\s*import\s/m, 'lib/payments/stripeRules.ts must have no imports at all');
  assert.doesNotMatch(pure, /require\(/);
  const boundary = stripComments(read(BOUNDARY));
  assert.match(boundary, /from '\.\/stripeRules'/);
  // lib/paymentRules.ts (D24): type-only imports are erased; a value import
  // would drag the supabase client in and make the node suite scan instead
  // of execute.
  const paymentRules = stripComments(read('lib/paymentRules.ts'));
  assert.doesNotMatch(paymentRules, /^\s*import\s+(?!type\b)/m, 'lib/paymentRules.ts may import types only');
  assert.doesNotMatch(paymentRules, /require\(/);
  // And lib/payments.ts re-exports the six names (the final sweep's two cancellation
  // predicates beside D24's four), so no importer moved.
  const payments = stripComments(read('lib/payments.ts'));
  assert.match(
    payments,
    /export \{\s*canOfferJobFunding,\s*isCancellationFeeKept,\s*isHeld,\s*isRefundQueued,\s*isReleased,\s*isReleaseRequested,?\s*\} from '\.\/paymentRules';/
  );
});

// ---------------------------------------------------------------------------
// 6b. The adapter (D3, D4, D19; lean D4) — two providers, one boundary
// ---------------------------------------------------------------------------

test('[static] the adapter selects two ways, and the stripe provider refuses when the card path is not ready', () => {
  const adapter = stripComments(read('lib/adapters/payments.ts'));
  const flat = flatten(read('lib/adapters/payments.ts'));
  // Lean D4: two-way selection at module load, still declared from the env var.
  assert.match(flat, /paymentsMode === 'stripe' \? createStripePaymentProvider\(\) : createDisabledPaymentProvider\(DISABLED_MESSAGE\)/);
  assert.match(adapter, /env\.EXPO_PUBLIC_PAYMENTS_MODE === 'stripe'/);
  // D4: the interface gained beginJobCheckout, and every provider answers it.
  // Idea 20: the customer's opt-in to save the card rides along.
  assert.match(adapter, /beginJobCheckout\(jobId: string, options\?: \{ saveCard\?: boolean \}\): Promise<JobCheckoutResult>;/);
  assert.equal((adapter.match(/beginJobCheckout: async/g) ?? []).length, 2, 'stripe and disabled each carry an arm');
  // The stripe provider reaches the card path through the one boundary and
  // never names the SDK itself.
  assert.match(adapter, /from '\.\.\/payments\/stripe'/);
  assert.doesNotMatch(adapter, /stripe-react-native/);
  assert.match(adapter, /return createPaymentSession\(jobId, \{ saveCard: options\?\.saveCard === true \}\);/);
  // Stripe release is release_job_payment.
  assert.match(adapter, /rpc\('release_job_payment', \{ p_job_id: jobId \}\)/);
  // D3 (R6c): a card tip is beginTipCheckout + the sheet, never the tip RPC from the client.
  assert.doesNotMatch(adapter, /begin_tip_payment/);
  // The SDK-absent / key-absent refusal guards both checkout methods. Pack 1, A15: release is a
  // database call, not a card one, so it never waits on the card SDK.
  const stripeProvider = adapter.slice(
    adapter.indexOf('function createStripePaymentProvider'),
    adapter.indexOf('function createDisabledPaymentProvider')
  );
  assert.equal((stripeProvider.match(/stripeReady\(\)/g) ?? []).length, 2, 'both checkout methods consult stripeReady(); release does not');
  assert.match(stripeProvider, /releaseJobPayment: async \(jobId\) => \{\s*const \{ data, error \} = await supabase\.rpc\('release_job_payment'/);
  // The disabled provider still refuses everything.
  assert.match(adapter, /releaseJobPayment: refuse/);
});

// ---------------------------------------------------------------------------
// 6c. CheckoutScreen's stripe branch (D4, D5, D6, D7, D13, D14, D15, D18, D22)
// ---------------------------------------------------------------------------

test('[static] CheckoutScreen takes the card through the adapter and the boundary, and polls before it claims held', () => {
  const src = read('screens/CheckoutScreen.tsx');
  const code = stripComments(src);
  // D18: the gate is disabled-only — stripe is not locked out.
  assert.match(code, /paymentsMode === 'disabled'/);
  assert.doesNotMatch(code, /paymentsMode !== 'sandbox'/);
  // D4: the SDK-absent / key-absent screen state is the one sentence, as a
  // permissionDenied state — never a spinner.
  assert.match(code, /stripe && !stripeReady\(\)[\s\S]{0,300}kind: 'permissionDenied'[\s\S]{0,200}STRIPE_UNAVAILABLE_MESSAGE/);
  // D5: create-payment through the adapter, the sheet through the boundary,
  // then the poll; the sandbox two-step is never called in stripe mode.
  assert.match(code, /paymentProvider\.beginJobCheckout\(job\.id, \{ saveCard: saveCard && !savedCard \}\)/);
  assert.match(code, /presentCheckoutSheet\(session\.data\)/);
  assert.match(code, /from '\.\.\/lib\/payments\/stripe'/);
  assert.doesNotMatch(code, /stripe-react-native/);
  assert.doesNotMatch(code, /\.rpc\(|\.from\(|functions\.invoke/);
  // Idea 20: the confirm pays with the saved card only on the path that named it.
  assert.match(code, /onConfirm=\{dialogPath === 'saved' && savedCard \? fundBySavedCard : fundByCard\}/);
  // A dismissed sheet: no alert, no poll, one re-read.
  assert.match(code, /sheet\.outcome === 'dismissed'[\s\S]{0,200}await loadPayment\(\);\s*return;/);
  assert.doesNotMatch(code, /dismissed'[\s\S]{0,120}alertAsync/);
  // D7: the poll — the classifier, the two constants, seen initialised true,
  // and JobConfirmed only off a row that reads held.
  assert.match(code, /classifyCheckoutPoll\(\{ status: data\?\.status \?\? null, seen \}\)/);
  assert.match(code, /let seen = true;/);
  assert.match(code, /Date\.now\(\) - startedAt < CHECKOUT_POLL_TIMEOUT_MS/);
  assert.match(code, /await sleep\(CHECKOUT_POLL_INTERVAL_MS\)/);
  assert.match(code, /outcome === 'held'[\s\S]{0,120}navigation\.replace\('JobConfirmed'/);
  assert.match(code, /outcome === 'gone'[\s\S]{0,80}setPhase\('gone'\)/);
  assert.match(code, /if \(activeRef\.current\) setPhase\('timeout'\);/);
  // The sheet's success never navigates by itself: JobConfirmed is reached
  // only from the poll or the recheck (lean D4: the sandbox hold is gone).
  const successPaths = code.match(/navigation\.replace\('JobConfirmed'/g) ?? [];
  assert.equal(successPaths.length, 3, 'held-continue, the poll, and the recheck');
  assert.doesNotMatch(code, /outcome === 'completed'[\s\S]{0,200}JobConfirmed/);
  // The confirming state: the template's spinner, the words in the header,
  // and no action bar (DetailScreen drops it while the state is not ready).
  assert.match(code, /phase === 'confirming'\s*\?[\s\S]{0,200}\{ kind: 'loading', variant: 'spinner' \}/);
  assert.match(src, /subtitle=\{phase === 'confirming' \? 'Confirming your payment…' : job\.title\}/);
  // The third branch never says failed and never offers a second payment.
  const timeoutBlock = src.slice(src.indexOf("phase === 'timeout'\n            ? ["), src.indexOf("stripe && windowClosed"));
  assert.ok(timeoutBlock.length > 0, 'the timeout section exists');
  assert.doesNotMatch(timeoutBlock, /\bfail/i);
  // Pack 1, A11: the card also shows after an outcome nobody knows (an ambiguous saved-card
  // answer), so it never says the payment was taken.
  assert.match(timeoutBlock, /The app hasn’t seen your payment\s+confirm yet\. Check back shortly\./);
  assert.doesNotMatch(timeoutBlock, /was taken|show as held/);
  // Pack 1, A11: the closed window names neither outcome — a late success can still land.
  const closedBlock = src.slice(src.indexOf('stripe && windowClosed'), src.indexOf('What you’re protecting'));
  assert.ok(closedBlock.length > 0, 'the closed-window section exists');
  assert.match(closedBlock, /The time to pay ran out, and the app hasn’t seen a\s+payment confirm\. Check back shortly\./);
  assert.doesNotMatch(closedBlock, /Nothing was charged/);
  assert.match(code, /phase === 'timeout' \|\| windowClosed \? \(\s*<FloatingAction title="Check Again"/);
  // D13 / D22: the all-in total is the headline — the row's charge_amount_cents
  // or the quote's total_cents — and the bare agreed price is never the total.
  assert.match(code, /quoteJobPrice\(amountCents\)/);
  assert.match(code, /total: payment\.charge_amount_cents/);
  assert.match(code, /total: quote\.total_cents/);
  assert.match(code, /Total Charged to Your Card/);
  assert.match(code, /`Protect \$\{formatBudget\(figures\.total\)\} by Card`/);
  // Idea 20: the confirm names the saved card when that is the path; otherwise "your card".
  assert.match(code, /`Charge \$\{formatBudget\(figures\?\.total \?\? null\)\} to \$\{dialogPath === 'saved' && savedCard \? cardLabel\(savedCard\) : 'your card'\}\?`/);
  assert.match(code, /disabled=\{funding \|\| !figures \|\| state\.kind !== 'ready'\}/);
  assert.match(code, /quoteError && !figures/);
  // D10: no client-side fee arithmetic.
  assert.doesNotMatch(code, /platformFeeCents|PLATFORM_FEE_RATE|workerPayoutCents|\* 0\.|\/ 100 \*/);
  // D14: the countdown reuses the one formatter; a closed window has no CTA.
  // C6: the window names the moment it closes, off the one formatter.
  assert.match(code, />Pay By<\/Text>\s*<Text style=\{styles\.summaryValue\}>\s*\{releaseAtLabel\(fundingDueMs as number, nowMs\)\}/);
  assert.match(code, /canOfferJobFunding\(\{ viewerId: user\?\.id, job, payment, nowMs \}\)/);
  assert.match(code, /windowClosed = hasWindow && nowMs >= /);
  // D15: the kill switch is read on focus and hides the CTA in every mode.
  assert.match(code, /fetchRemoteConfig\(\)\.then\(\(config\) => \{\s*if \(!active\) return;\s*setPaymentsEnabled\(config\.paymentsEnabled\);\s*setConfigRead\(true\);/);
  assert.match(code, /!paymentsEnabled \? undefined/);
  // Lean D4: the sandbox strings are gone with the sandbox mode.
  assert.doesNotMatch(code, /TEST MODE|test mode|\(test\)/);
  // C4: one action word — Pay & protect.
  assert.match(code, /confirmText=\{PAY_AND_PROTECT\}/);
  assert.doesNotMatch(code, /Authorize & protect|Finish protecting/);
  // The stripe copy never says paid, and the sheet's success is never "held".
  const stripeCopy = [
    'Your card is charged the all-in total now, through the secure payment sheet.',
    'The app hasn’t seen your payment confirm yet.',
    'Nothing is held for this job.',
  ];
  for (const sentence of stripeCopy) assert.ok(src.includes(sentence), `missing: ${sentence}`);
  assert.doesNotMatch(code, /\bpaid\b(?! early)/i);
});

// ---------------------------------------------------------------------------
// 6d. The customer screens (D3, D14, D15, D16, D23) — and the loop that cannot come back
// ---------------------------------------------------------------------------

test('[static] a held row with release_requested_at cannot bounce between ReviewAndTip and ApproveOrDispute', () => {
  const review = stripComments(read('screens/ReviewAndTipScreen.tsx'));
  const approve = stripComments(read('screens/ApproveOrDisputeScreen.tsx'));
  // ReviewAndTip's gate admits the requested row: the only redirect back to
  // approval is behind `!released && !releaseRequested`.
  assert.match(review, /const releaseRequested = !!payment && isReleaseRequested\(payment\);/);
  assert.match(review, /payment && isHeld\(payment\) && !releaseRequested\s*\?[\s\S]{0,400}navigation\.replace\('ApproveOrDispute'/);
  assert.equal((review.match(/navigation\.replace\('ApproveOrDispute'/g) ?? []).length, 1);
  // ApproveOrDispute's approve CTA consults it: `held` excludes a requested
  // row, and a requested row is settled — it moves ON to review, never
  // offering approval again.
  assert.match(approve, /const releaseRequested = !!payment && isReleaseRequested\(payment\);/);
  assert.match(approve, /const held = !!payment && isHeld\(payment\) && !releaseRequested;/);
  assert.match(approve, /const settled = released \|\| releaseRequested;/);
  assert.match(approve, /settled\s*\?\s*\(\) => navigation\.replace\('ReviewAndTip'/);
  assert.match(approve, /paymentProvider\.releaseJobPayment\(job\.id\)/);
  // D23 (5): the truth on the approved row — on its way, released only when
  // the transfer lands — and never "paid".
  // C4: the eyebrow is PAYMENT; the caption under the charge says "Approved — on its way".
  assert.match(approve, /releaseRequested=\{releaseRequested\}/);
  assert.match(approve, /You approved the work\. The payment is on its way to the worker and shows as released when the transfer lands\./);
  assert.match(approve, /Approved automatically with no issue reported\. The payment is on its way/);
  assert.doesNotMatch(approve, /Released automatically with no issue reported\. The payment is on its way/, 'requested is never called released');
  assert.match(review, /releaseRequested=\{!!payment\.release_requested_at\}/);
  // "can’t be paid early / until …" are honest negations; an affirmed "paid" is not.
  for (const [name, src] of [['ReviewAndTip', review], ['ApproveOrDispute', approve]]) {
    assert.doesNotMatch(src, /\bpaid\b(?! early| out| until)/i, `${name} must never say paid`);
  }
  // D15: both read the kill switch on focus; approve hides its release CTA.
  assert.match(approve, /fetchRemoteConfig\(\)\.then\(\(config\) => \{\s*if \(active\) setPaymentsEnabled\(config\.paymentsEnabled\);/);
  assert.match(review, /fetchRemoteConfig\(\)\.then\(\(config\) => \{\s*if \(active\) setPaymentsEnabled\(config\.paymentsEnabled\);/);
  // S6 (N3): and to a card dispute on the held payment (release_job_payment refuses it).
  assert.match(approve, /const releaseAllowed = paymentsMode !== 'disabled' && paymentsEnabled && !disputeHold;/);
  // Codex R12: a payment with a recorded refund failure reads the owner's shorter label (tests/payoutPromise.test.mjs).
  assert.match(approve, /held\s*\?\s*releaseAllowed\s*\?\s*isRefundFailureRecorded\(payment\) \? 'Approve the Work' : `Approve & Release/);
  // D3 (R6c): stripe mode shows the CARD tip controls behind the kill switch
  // and the release gate, and keeps the review section.
  assert.match(review, /: !stripe \? 'none'\s*: !paymentsEnabled \? 'paused'/);
  assert.match(review, /\) : tipView !== 'none' \? \([\s\S]{0,400}tipView === 'paused' \?/);
  assert.match(review, /Tip by Card/);
  assert.match(review, /<ReviewSection/);
  assert.doesNotMatch(review, /paymentsMode !== 'sandbox'/);
  // C4: one eyebrow (lean D4: no sandbox arm).
  assert.match(review, /\{paymentEyebrow\(\)\}/);
  assert.match(approve, /\{paymentEyebrow\(\)\}/);
});

test('[static] ClientJobDetail offers Review on an approved row, counts down an unfunded one, and hides checkout when paused', () => {
  const src = read('screens/ClientJobDetailScreen.tsx');
  const code = stripComments(src);
  // D23 (6): the completed branch offers Review for a requested row, after
  // the released card and before the legacy no-payment review.
  const completed = code.slice(code.indexOf("job.status === 'completed' ?"));
  const releasedAt = completed.indexOf('isReleased(payment) ? (');
  // Codex R7-A3: the approved card asks the one payout rule (no card beside a refund).
  const requestedAt = completed.indexOf('isPayoutOnItsWay(payment) ? (');
  const legacyAt = completed.indexOf('<ReviewSection');
  assert.ok(releasedAt > 0 && requestedAt > releasedAt && legacyAt > requestedAt);
  assert.match(completed, /Work Approved — Payout on Its Way/);
  assert.match(completed, /shows as released when the transfer\s+lands/);
  // 2026-09-26 (the refresh, audit M-1): the review is the page's pinned primary,
  // offered on a released OR requested row — the card keeps its copy.
  assert.match(
    code,
    /case 'completed':\s*return payment && \(isReleased\(payment\) \|\| releaseRequested \|\| payment\.status === 'refunded' \|\| payment\.status === 'partially_refunded'\)[\s\S]{0,200}navigation\.navigate\('ReviewAndTip'/
  );
  // D14: the countdown reuses the one formatter; a closed window has no CTA
  // and a re-read.
  assert.match(code, /releaseAtLabel\(\s*fundingDueMs as number,\s*serverNowMs\(\)\s*\)/);
  assert.match(code, /payment && fundingWindowClosed \? \(/);
  // The slice ends at the card's OWN `: payment ? (` — the cancelled branch above it (final
  // sweep) has one of its own, so the search starts at the card.
  const closedAt = code.indexOf('payment && fundingWindowClosed ? (');
  const closedCard = code.slice(closedAt, code.indexOf(') : payment ? (', closedAt));
  // FIX-RUN B5: the closed window reads as a payment that didn't go through in time.
  assert.match(closedCard, />\{paymentEyebrow\(\)\}</);
  // Pack 1, A11: the row is unfunded, not voided — a late success can still land (held, or
  // refunded once the row is voided), so the card never says nothing was charged.
  assert.match(closedCard, /The time to pay ran out, and the app hasn’t seen a payment confirm\.\s+Tap Check again in a moment\./);
  assert.doesNotMatch(closedCard, /Nothing was charged/);
  assert.match(closedCard, /title="Check Again"/);
  assert.doesNotMatch(closedCard, /navigate\('Checkout'/);
  // D15: the checkout CTA is behind the kill switch.
  // 2026-09-26: the checkout CTA is the pinned primary, still behind the kill switch.
  assert.match(code, /canFundNow \? \(paymentsEnabled \? \{ label: 'Protect Payment in Checkout'/);
  // D16 → C4: one eyebrow in every state — the protected,
  // window-closed and approved cards, and (final sweep) the cancelled job's.
  assert.equal((code.match(/paymentEyebrow\(\)/g) ?? []).length, 4);
  assert.doesNotMatch(code, /PROTECTED PAYMENT|APPROVED · PAYOUT ON ITS WAY/);
  // A5 (2026-10-03): the accept confirm's body is the one shared text in lib/offerCopy.ts, which
  // the job page renders with the resolved mode; the checkout sentence lives there.
  assert.match(code, /message=\{acceptOfferConfirmMessage\(\{/);
  assert.match(stripComments(read('lib/offerCopy.ts')), /Next you’ll protect the payment in checkout\./);
  assert.doesNotMatch(code, /\bpaid\b(?! early| out| until)/i);
  // JobConfirmed's note is the card sentence only (lean D4: no test-mode arm).
  const confirmed = stripComments(read('screens/JobConfirmedScreen.tsx'));
  assert.doesNotMatch(confirmed, /Test mode/);
  // C8: the caption carries "held in protection"; the note says what it means, once.
  assert.match(confirmed, /Your card was charged\. Nothing reaches the worker until the finished work is approved\./);
  assert.doesNotMatch(confirmed, /<StatusPill/);
});

// ---------------------------------------------------------------------------
// 6e. app.config.ts (D8, D17) — Build A's config-only native changes
// ---------------------------------------------------------------------------

test('[static] app.config.ts declares no unused entitlement (no merchant identifier, no Time Sensitive), no Google Pay, and "Brazos" in every usage string', () => {
  const config = stripComments(read('app.config.ts'));
  const flat = config.replace(/\s+/g, ' ');
  // FIX-RUN B13 (2026-10-03, operator switched on): still an options object (a
  // bare string crashes withStripeIos), but without merchantIdentifier, so no
  // Apple Pay entitlement is written for a wallet the sheet never offers.
  assert.match(flat, /\['@stripe\/stripe-react-native', \{ enableGooglePay: false \}\]/);
  assert.doesNotMatch(flat, /merchantIdentifier/);
  // The sheet never asks for Apple Pay (D8).
  assert.doesNotMatch(stripComments(read('lib/payments/stripe.ts')), /applePay/);
  // Nothing sends a Time Sensitive notification, so nothing declares one —
  // neither as an entitlement nor as an Info.plist key.
  assert.doesNotMatch(flat, /time-sensitive/);
  assert.doesNotMatch(flat, /entitlements:/);
  // D17: the five usage strings (lean D3a removed expo-audio's), and the app's own name unchanged.
  const usage = [...config.matchAll(/'(Brazos|BRAZOS) uses [^']+'/g)].map((m) => m[0]);
  assert.equal(usage.length, 5, `five usage strings (saw ${usage.length})`);
  for (const sentence of usage) assert.match(sentence, /^'Brazos uses /, `prose says Brazos: ${sentence}`);
  assert.match(config, /slug: 'BRAZOS'/);
  assert.match(config, /production: 'BRAZOS'/);
});

// ---------------------------------------------------------------------------
// 7. The kill switch's fallback (D15) — executed
// ---------------------------------------------------------------------------

test('D15 · paymentsEnabled falls back to true, and a failed config read never locks a customer out', async () => {
  // lib/remoteConfig.ts imports the supabase client, so it is executed the
  // way tests/fundingPath.test.mjs used to execute lib/payments.ts: types
  // stripped, the one value import stubbed to null. The stub THROWS inside
  // fetchRemoteConfig's try, which is exactly the failed-read path.
  const { stripTypeScriptTypes } = await import('node:module');
  const js = stripTypeScriptTypes(read('lib/remoteConfig.ts'), { mode: 'strip' });
  const stubbed = js.replace(/import \{ supabase \} from '\.\/supabase';/, 'const supabase = null;');
  assert.notEqual(stubbed, js, 'the supabase import must be found and stubbed');
  const url = 'data:text/javascript;charset=utf-8;base64,' + Buffer.from(stubbed, 'utf8').toString('base64');
  const config = await import(url);

  assert.equal(config.FALLBACK.paymentsEnabled, true, 'the permissive fallback: never lock a paying customer out');
  assert.deepEqual(Object.keys(config.FALLBACK).sort(), [
    'maintenanceMessage',
    'maintenanceMode',
    'minimumSupportedVersion',
    'paymentsEnabled',
    'postingEnabled',
  ]);

  const log = console.log;
  console.log = () => {};
  try {
    const result = await config.fetchRemoteConfig();
    assert.deepEqual(result, config.FALLBACK, 'a failed read resolves to FALLBACK, never rejects');
    assert.equal(result.paymentsEnabled, true);
  } finally {
    console.log = log;
  }

  // A4-05: the merge reads the switch as the server does (executed in tests/remoteConfig.test.mjs).
  const source = stripComments(read('lib/remoteConfig.ts'));
  assert.match(source, /paymentsEnabled: asSwitch\(byKey, 'paymentsEnabled', FALLBACK\.paymentsEnabled\)/);
  assert.match(source, /paymentsEnabled: boolean;/);
});

test('R3-1 (UA-01): after a sheet error only a held row goes to the poll; every other read says "The payment did not finish", never "not charged"', async () => {
  const { isHeld } = await import(pathToFileURL(join(root, 'lib/paymentRules.ts')).href);
  const src = read('screens/CheckoutScreen.tsx').replace(/\r\n/g, '\n');
  const start = src.indexOf('  async function fundByCard() {');
  const end = src.indexOf('\n  /**\n   * The manual re-read', start);
  assert.ok(start > 0 && end > start, 'fundByCard');
  const CLAIM = /not charged|nothing (was|has been) charged/i;
  assert.doesNotMatch(stripComments(src.slice(start, end)), CLAIM, 'no claim about a charge anywhere in fundByCard');
  const NAMES = ['fundingRef', 'setFunding', 'setConfirmVisible', 'paymentProvider', 'job', 'saveCard', 'savedCard', 'alertAsync',
    'userMessage', 'loadPayment', 'presentCheckoutSheet', 'fetchJobPayment', 'isHeld', 'confirmPayment'];
  const build = new Function(...NAMES, `${src.slice(start, end)}\nreturn fundByCard;`);
  const run = async (readAnswer, session = { data: { paymentId: 'p1' }, error: null }) => {
    const log = [];
    const fundByCard = build(
      { current: false }, () => {}, () => {},
      { beginJobCheckout: async () => session },
      { id: 'j1' }, false, null,
      async (title, body) => log.push(`alert ${title}`, body),
      (e, fallback) => e?.message ?? fallback,
      async () => log.push('reload'),
      async () => (log.push('sheet'), { outcome: 'failed', error: { message: 'Something went wrong.' } }),
      async () => (log.push('read'), readAnswer),
      isHeld,
      async () => log.push('poll')
    );
    await fundByCard();
    return log;
  };
  // The ledger already says held: the confirmed path, as before.
  assert.deepEqual(await run({ data: { status: 'held' }, error: null }), ['sheet', 'read', 'poll']);
  // Every other read: one alert, then the page re-reads; no poll.
  const BODY = 'Something went wrong.\n\nYour accepted offer is unchanged. You can try again. If this payment already went through, you will not pay twice: Brazos refunds any extra charge in full.';
  for (const answer of [
    { data: { status: 'unfunded' }, error: null },
    { data: null, error: null },
    { data: null, error: { message: 'offline' } },
    { data: { status: 'pending' }, error: null },
    { data: { status: 'authorized' }, error: null },
  ]) {
    const log = await run(answer);
    assert.deepEqual(log, ['sheet', 'read', 'alert The payment did not finish', BODY, 'reload'], JSON.stringify(answer));
    assert.ok(log[3].includes('If this payment already went through, you will not pay twice: Brazos refunds any extra charge in full.'));
    assert.ok(!log.some((entry) => CLAIM.test(entry)), 'never a claim about a charge');
  }
  // R3-1 (c): a stored intent already settled: no sheet, straight to the poll.
  assert.deepEqual(await run(null, { data: { paymentId: 'p1', confirmed: true }, error: null }), ['poll']);
  // PAY-R T1 (PC-01): create-payment refuses or fails. A held read goes to the poll, with no alert.
  const refused = { data: null, error: { message: 'This job already has a protected payment' } };
  assert.deepEqual(await run({ data: { status: 'held' }, error: null }, refused), ['read', 'poll']);
  // Every other read: the server's own sentence, no claim about a charge, then the page re-reads.
  for (const answer of [{ data: { status: 'unfunded' }, error: null }, { data: null, error: { message: 'offline' } }]) {
    const log = await run(answer, refused);
    assert.deepEqual(log, ['read', 'alert Could not start the payment',
      'This job already has a protected payment\n\nYour accepted offer is unchanged.', 'reload'], JSON.stringify(answer));
    assert.ok(!log.some((entry) => CLAIM.test(entry)), 'never a claim about a charge');
  }
});

test('PAY-R T3 (PC-03): "Check Again" on an unfunded row inside its window brings the pay button back', async () => {
  const { isHeld, canOfferJobFunding } = await import(pathToFileURL(join(root, 'lib/paymentRules.ts')).href);
  const src = read('screens/CheckoutScreen.tsx').replace(/\r\n/g, '\n');
  const start = src.indexOf('  async function recheck() {');
  const end = src.indexOf('\n  const stripeCtaTitle', start);
  assert.ok(start > 0 && end > start, 'recheck');
  const NAMES = ['loadPayment', 'isHeld', 'setPhase', 'navigation', 'job', 'phase', 'stripe', 'loadQuote',
    'canOfferJobFunding', 'user', 'serverNowMs'];
  const build = new Function(...NAMES, `${src.slice(start, end)}\nreturn recheck;`);
  const NOW = Date.parse('2026-11-17T12:00:00Z');
  const job = { id: 'j1', client_id: 'c1', status: 'assigned', assigned_worker_id: 'w1' };
  const run = async (row, phase = 'timeout') => {
    const phases = [];
    const recheck = build(async () => row, isHeld, (p) => phases.push(p), { replace: () => phases.push('confirmed') },
      job, phase, true, async () => {}, canOfferJobFunding, { id: 'c1' }, () => NOW);
    await recheck();
    return phases;
  };
  const unfunded = (due) => ({ status: 'unfunded', funding_due_at: due, charge_amount_cents: 1000 });
  assert.deepEqual(await run(unfunded('2026-11-17T13:00:00Z')), ['idle'], 'inside the window: the pay button returns');
  assert.deepEqual(await run(unfunded('2026-11-17T11:00:00Z')), [], 'a lapsed row keeps Check Again');
  assert.deepEqual(await run({ status: 'held' }), ['idle', 'confirmed']);
  assert.deepEqual(await run(null), ['gone']);
  // TRUTH-R (R1): a read that FAILED (loadPayment's undefined) is not "no row": Check Again stays.
  assert.deepEqual(await run(undefined), [], 'a failed read keeps Check Again');
});

test('TRUTH-R R1: the "did not go through" card never shows beside a held row', () => {
  const src = read('screens/CheckoutScreen.tsx').replace(/\s+/g, ' ');
  const guard = src.match(/\.\.\.\((phase === 'gone'[^?]*?) \? \[ \{ title: 'The Payment Did Not Go Through'/);
  assert.ok(guard, 'the gone card');
  const shows = new Function('phase', 'held', `return Boolean(${guard[1]});`);
  assert.equal(shows('gone', true), false, 'held: no "Nothing is held" card');
  assert.equal(shows('gone', false), true, 'nothing held: the card');
  assert.equal(shows('timeout', false), false);
});

test('PAY-R T4 (PC-05): the tip screen makes no claim about a charge it cannot know', async () => {
  const CLAIM = /not charged|nothing (was|has been) charged/i;
  const src = read('screens/ReviewAndTipScreen.tsx').replace(/\r\n/g, '\n');
  assert.doesNotMatch(src, CLAIM, 'no claim about a charge anywhere on the tip screen');
  const slice = (from, to) => {
    const start = src.indexOf(from);
    const end = src.indexOf(to, start);
    assert.ok(start > 0 && end > start, from);
    return src.slice(start, end);
  };
  const alerts = [];
  const alertAsync = async (title, body) => alerts.push(title, body);
  const userMessage = (e, fallback) => e?.message ?? fallback;
  // A refusal of create-payment: the server's own sentence alone.
  const startCardTip = new Function('tipValid', 'tipCents', 'sendingTipRef', 'setSendingTip', 'paymentProvider', 'job',
    'alertAsync', 'userMessage', 'load',
    `${slice('  async function startCardTip() {', '\n  /** Step two')}\nreturn startCardTip;`)(
    true, 500, { current: false }, () => {},
    { beginTipCheckout: async () => ({ data: null, error: { message: 'A tip was already added to this job' } }) },
    { id: 'j1' }, alertAsync, userMessage, async () => alerts.push('reload'));
  await startCardTip();
  assert.deepEqual(alerts.splice(0), ['Could not start the tip', 'A tip was already added to this job', 'reload']);
  // A sheet error that is not a plain cancel: the sheet's own error, then "You can try again."
  const chargeTip = new Function('tipSessionRef', 'sendingTipRef', 'setSendingTip', 'setConfirmTip', 'presentCheckoutSheet',
    'activeRef', 'load', 'alertAsync', 'userMessage', 'confirmCardTip',
    `${slice('  async function chargeTip() {', '\n  /**\n   * The poll')}\nreturn chargeTip;`)(
    { current: { paymentId: 't1' } }, { current: false }, () => {}, () => {},
    async () => ({ outcome: 'failed', error: { message: 'Your card was declined.' } }),
    { current: true }, async () => alerts.push('reload'), alertAsync, userMessage, async () => alerts.push('poll'));
  await chargeTip();
  assert.deepEqual(alerts.splice(0), ['The payment did not finish', 'Your card was declined.\n\nYou can try again.', 'reload']);
});

test('TRUTH-R R3a: with no fresh tip row after the start, no dialog opens and the start-failure alert shows', async () => {
  const src = read('screens/ReviewAndTipScreen.tsx').replace(/\r\n/g, '\n');
  const start = src.indexOf('  async function startCardTip() {');
  const end = src.indexOf('\n  /** Step two', start);
  assert.ok(start > 0 && end > start, 'startCardTip');
  const NAMES = ['tipValid', 'tipCents', 'sendingTipRef', 'setSendingTip', 'paymentProvider', 'job', 'alertAsync', 'userMessage',
    'load', 'fetchJobTip', 'activeRef', 'setTip', 'earlierTipNotice', 'formatBudget', 'confirmCardTip', 'tipSessionRef',
    'setTipPhase', 'setConfirmTip'];
  const build = new Function(...NAMES, `${src.slice(start, end)}\nreturn startCardTip;`);
  const run = async (tipRead) => {
    const log = [];
    const tipSessionRef = { current: null };
    const busy = { current: false };
    const startCardTip = build(true, 1000, busy, (v) => log.push(`busy ${v}`),
      { beginTipCheckout: async () => ({ data: { paymentId: 't1', clientSecret: 's', customerId: 'c', ephemeralKeySecret: 'e' }, error: null }) },
      { id: 'j1' }, async (title, body) => log.push(title, body), (e, fallback) => e?.message ?? fallback,
      async () => log.push('reload'), async () => tipRead, { current: true }, () => log.push('set tip'), () => null,
      (c) => `$${c / 100}`, async () => log.push('poll'), tipSessionRef, (p) => log.push(`phase ${p}`), (v) => log.push(`dialog ${v}`));
    await startCardTip();
    return { log, session: tipSessionRef.current, busy: busy.current };
  };
  const failed = await run({ data: null, error: { message: 'Can’t reach Brazos right now.' } });
  assert.deepEqual(failed, { log: ['busy true', 'Could not start the tip', 'Can’t reach Brazos right now.', 'reload', 'busy false'], session: null, busy: false },
    'a failed read: the alert, a reload, no dialog, no session kept');
  const none = await run({ data: null, error: null });
  assert.deepEqual(none.log, ['busy true', 'Could not start the tip', 'Check your connection and try again.', 'reload', 'busy false']);
  const fresh = await run({ data: { id: 't1', status: 'unfunded', amount_cents: 1000, charge_amount_cents: 1060 }, error: null });
  assert.deepEqual(fresh.log, ['busy true', 'set tip', 'phase idle', 'dialog true', 'busy false'], 'the control: the fresh row, then the dialog');
  assert.equal(fresh.session.paymentId, 't1');
});

test('TRUTH-R R3b: one tipView decides the tip card, in the chain’s order; "A tip is still open below." only beside the controls', () => {
  const src = read('screens/ReviewAndTipScreen.tsx').replace(/\s+/g, ' ');
  const derive = src.match(/const tipView = ([^;]*);/);
  assert.ok(derive, 'the one tipView');
  const tipViewOf = new Function('tipDone', 'tip', 'paymentsMode', 'stripe', 'paymentsEnabled', 'payment', 'released', 'stripeReady', 'tipPhase',
    `return ${derive[1]};`);
  // Each row lifts ONE more gate; every later gate stays shut, so two conditions in the wrong order turn a row red.
  const no = () => false;
  const yes = () => true;
  const TABLE = [
    [[true, {}, 'disabled', false, false, null, false, no, 'timeout'], 'done'],
    [[false, null, 'disabled', false, false, null, false, no, 'timeout'], 'disabled'],
    [[false, null, 'stripe', false, false, null, false, no, 'timeout'], 'none'],
    [[false, null, 'stripe', true, false, null, false, no, 'timeout'], 'paused'],
    [[false, null, 'stripe', true, true, null, false, no, 'timeout'], 'noPayment'],
    [[false, null, 'stripe', true, true, { status: 'refunded' }, false, no, 'timeout'], 'refunded'],
    [[false, null, 'stripe', true, true, {}, false, no, 'timeout'], 'notReleased'],
    [[false, null, 'stripe', true, true, {}, true, no, 'timeout'], 'unavailable'],
    [[false, null, 'stripe', true, true, {}, true, yes, 'confirming'], 'confirming'],
    [[false, null, 'stripe', true, true, {}, true, yes, 'timeout'], 'timeout'],
    [[false, null, 'stripe', true, true, {}, true, yes, 'idle'], 'controls'],
    [[false, null, 'stripe', true, true, {}, true, yes, 'gone'], 'controls'],
  ];
  for (const [args, view] of TABLE) assert.equal(tipViewOf(...args), view, view);
  const tail = src.match(/That closes the job\.(.*?)<\/Text>/);
  assert.ok(tail, 'the thanks note');
  const second = tail[1].match(/^\{(.*)\}$/);
  assert.ok(second, 'the second sentence is conditional');
  const note = (view) => `That closes the job.${new Function('tipView', `return ${second[1]};`)(view) ?? ''}`;
  for (const [, view] of TABLE) {
    assert.equal(note(view), view === 'controls' ? 'That closes the job. A tip is still open below.' : 'That closes the job.', view);
  }
});
