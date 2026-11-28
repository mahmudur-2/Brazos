// ============================================================================
// Brazos · create-payment  (Supabase Edge Function, Deno)
//
// The customer taps "protect this payment". This function starts the provider
// side of a job payment that is already held in protection by the database,
// and hands the client the three short-lived strings its payment sheet needs.
//
//   Deploy:  npx supabase functions deploy create-payment
//
// ---------------------------------------------------------------------------
// NO EDGE FUNCTION COMPUTES A MONETARY AMOUNT
// ---------------------------------------------------------------------------
// The one number this function sends to the provider is charge_amount_cents,
// read VERBATIM from the payments row begin_job_payment() returned. That column
// is GENERATED in the database as amount_cents + customer_fee_cents +
// tax_cents, so it cannot drift from the ledger. If it is null or not a
// positive integer this function refuses — it never substitutes a computed one.
// A cent derived in this file would be a defect even if it produced the right
// answer.
//
// ---------------------------------------------------------------------------
// WHO IS ALLOWED — TWO DIFFERENT CREDENTIALS, ON PURPOSE
// ---------------------------------------------------------------------------
// begin_job_payment() runs AS THE CALLER: the caller's own Authorization
// header is forwarded to PostgREST with the publishable key as apikey, so the
// database sees the real user and its own checks decide whether this person may
// pay for this job. This function holds no authority over that and must not: it
// never calls that RPC with the service key.
//
// attach_provider_ref() and the customer reference are service_role, because
// they are writes no client may make. Before any of it, verifiedUser() asks the
// auth server who the token belongs to (lean K1): the platform's verify_jwt is
// no proof, since it admits the public key. The RPC grants are the real
// defence, as always.
//
// ---------------------------------------------------------------------------
// WHY A STORED CUSTOMER REFERENCE AND NOT AN IDEMPOTENCY KEY
// ---------------------------------------------------------------------------
// A provider idempotency key expires after roughly 24 hours. Keyed on the user
// id it would return the same customer for a day and then silently mint a new
// one — a fresh customer, and every saved card gone, every day. Only a stored
// reference gives durable reuse, so the id lives on
// payment_accounts.stripe_customer_id (RLS on, no policies, no client grants)
// and is reached through get_payment_customer / set_payment_customer. The
// idempotency key below is still sent, but only as a short-window guard
// against a double tap.
//
// WHY plain fetch: same reason as send-push. No SDK, no import map, no version
// drift. Every provider call here is form-encoded.
//
// ---------------------------------------------------------------------------
// THE TIP (R6c, D4) — the same function, one extra body field
// ---------------------------------------------------------------------------
// A body carrying tipAmountCents (or tip_amount_cents), an integer number of
// cents greater than zero, starts a TIP instead of the job payment: the one
// difference is which RPC the database decides with — begin_tip_payment(),
// called AS THE CALLER exactly as begin_job_payment() is, with the caller's
// own token and the publishable key. begin_tip_payment() enforces the kill switch,
// ownership, that the job is completed, that the job payment released first,
// one tip per job and both tip ceilings — and its refusals are passed through
// verbatim, as the job path's are. Everything after step 1 is shared and
// unchanged: the customer, the ephemeral key, the intent for the tip row's
// own charge_amount_cents under brazos-intent-<its own id>, the provider ref,
// and the job path's answers. A body without the field is the job
// path, byte for byte. A malformed tip amount is a 400 before any RPC call.
//
// ---------------------------------------------------------------------------
// IDEA 20 (2026-09-30) — THE SAVED CARD, two more body fields on the job path
// ---------------------------------------------------------------------------
// `saveCard` is the customer's own opt-in at Checkout ("Save this card for
// one-tap hiring", off by default), sent on every job checkout and applied
// every time: true sets setup_future_usage=off_session on the intent, so the
// card the sheet takes is kept on the provider's customer for later; false
// clears it. (It is never compared with the intent's creation response, which
// an idempotent replay returns unchanged.)
//
// `useSavedCard: true` with `paymentMethodId` is Confirm on a one-tap hire:
// the same intent the sheet would have used (created under the same idempotency
// key with the same fields, or resumed from the row's provider_ref, so Checkout can still take the job
// over afterwards), confirmed off-session with THAT card — the one the app
// named — once the provider says it is on this caller's customer. The
// ledger decides nothing new: begin_job_payment() still decides, as the
// caller, and the webhook still marks the row held. A card decline — or a
// card that needs the customer present — answers 402 with `declined: true`
// and sends the push that opens Checkout (enqueue_payment_declined) — once: a
// later tap on an intent the bank is already holding for the customer
// (requires_action) gets the same answer and no second push. Any other
// failure is the provider's: 502, no push; `ambiguous: true` when the charge's
// outcome is unknown, so the app watches the ledger instead of guessing.
//
// ---------------------------------------------------------------------------
// S1 (2026-11-28) — STRIPE'S ANSWER BEFORE A NEW CHARGE
// ---------------------------------------------------------------------------
// begin_job_payment() and begin_tip_payment() never void a row whose intent may still take money
// (20261128020000_stripe_truth_first.sql): they refuse with hint earlier_payment_open and that row's
// id. endEarlier() then asks the provider the way process-settlements' intent pass does (cancel, then
// read when the cancel proves nothing) and records only what intentReading proves, through the
// webhook's two doors; the database is then asked once more. A resumed row whose intent the provider
// cancelled is ended the same way. Anything else refuses: an unreadable answer never counts as
// "nothing settled".
// S1b (the Gemini review of S1): endEarlier answers on the row as it is after the fact; an earlier intent
// the provider is still settling is that row's payment; an unproven answer keeps the refusal's sentence;
// two rounds at most; a resumed cancelled intent is ended from its one read; the saved-card path never
// confirms an intent cancelled since step 1.
// ============================================================================

import { notConfigured, PUBLISHABLE_KEY, SECRET_KEY, serviceHeaders, verifiedUser } from '../_shared/serviceAuth.ts';
import { refuseUnadmitted } from '../_shared/rateLimit.ts';
import { intentReading } from '../process-settlements/classify.mjs';

const STRIPE_API = 'https://api.stripe.com';

// Idea 20: an intent created without payment_method_types takes the account's
// automatic payment methods, and the provider refuses to confirm one on the
// server without a return URL. A saved card never redirects; the app's own
// scheme is the honest answer for the methods that would.
const OFF_SESSION_RETURN_URL = 'brazos://checkout';

// The account's configured API version, taken from the registered webhook
// destination. It is pinned on the ephemeral key ONLY: that key is handed to
// the mobile SDK, which refuses one minted under a version it does not speak.
// R6 NOTE: if the payment sheet rejects the key, this single line is the fix —
// the SDK publishes the version string it expects.
const STRIPE_VERSION = '2026-08-26.dahlia';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') ?? '';
const STRIPE_SECRET_KEY = Deno.env.get('STRIPE_SECRET_KEY') ?? '';

type PaymentRow = {
  id?: string;
  charge_amount_cents?: number | null;
  provider_ref?: string | null;
};

function json(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

/** A service_role RPC: writes no client may make. */
async function serviceRpc(fn: string, args: Record<string, unknown>): Promise<Response> {
  return fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: serviceHeaders(),
    body: JSON.stringify(args),
  });
}

/** A provider call. Form-encoded, always; an idempotency key when one is given. */
async function stripe(
  path: string,
  fields: Record<string, string>,
  idempotencyKey?: string,
  version?: string
): Promise<{ ok: boolean; status: number; body: Record<string, unknown> }> {
  const headers: Record<string, string> = {
    Authorization: `Bearer ${STRIPE_SECRET_KEY}`,
    'Content-Type': 'application/x-www-form-urlencoded',
  };
  if (idempotencyKey) headers['Idempotency-Key'] = idempotencyKey;
  if (version) headers['Stripe-Version'] = version;

  const res = await fetch(`${STRIPE_API}${path}`, {
    method: 'POST',
    headers,
    body: new URLSearchParams(fields).toString(),
  });
  const body = (await res.json().catch(() => ({}))) as Record<string, unknown>;
  return { ok: res.ok, status: res.status, body };
}

/** A provider read (idea 20): the customer's saved cards. */
async function stripeGet(path: string): Promise<{ ok: boolean; status: number; body: Record<string, unknown> }> {
  const res = await fetch(`${STRIPE_API}${path}`, {
    headers: { Authorization: `Bearer ${STRIPE_SECRET_KEY}` },
  });
  const body = (await res.json().catch(() => ({}))) as Record<string, unknown>;
  return { ok: res.ok, status: res.status, body };
}

/** An intent the provider already settled: never confirmed or charged again. */
function isSettled(status: unknown): boolean {
  return status === 'succeeded' || status === 'processing' || status === 'requires_capture';
}

/** S1: a fact the drain's intentReading proved, as the webhook stores it. */
type Fact = { id: string; type: string; payload: object };

/**
 * S1: the webhook's own two doors (process-settlements' storeAndApply): the payment_events insert (a 409
 * means already stored), then apply_payment_event. True when the fact was applied to this payment.
 */
async function recordFact(event: Fact, paymentId: string): Promise<boolean> {
  const stored = await fetch(`${SUPABASE_URL}/rest/v1/payment_events`, {
    method: 'POST',
    headers: { ...serviceHeaders(), Prefer: 'return=minimal' },
    body: JSON.stringify({ id: event.id, type: event.type, account_id: null, payload: event.payload }),
  });
  if (!stored.ok && stored.status !== 409) return false;
  const applied = await serviceRpc('apply_payment_event', { p_event_id: event.id });
  const answer = (applied.ok ? await applied.json().catch(() => null) : null) as { ok?: unknown; payment_id?: unknown } | null;
  return answer?.ok === true && answer.payment_id === paymentId;
}

/** S1: the caller's own payment row, read with the service headers; undefined when unreadable. */
async function callerRow(paymentId: string, payerId: string): Promise<{ provider_ref?: unknown; status?: unknown } | undefined> {
  const read = await fetch(
    `${SUPABASE_URL}/rest/v1/payments?id=eq.${encodeURIComponent(paymentId)}&payer_id=eq.${encodeURIComponent(payerId)}` +
      '&select=provider_ref,status',
    { headers: serviceHeaders() }
  );
  const rows = (read.ok ? await read.json().catch(() => null) : null) as unknown;
  return Array.isArray(rows) ? (rows[0] as { provider_ref?: unknown; status?: unknown } | undefined) : undefined;
}

/**
 * S1: an earlier row of the caller whose intent may still take money, asked at the provider the way
 * process-settlements' intent pass asks (cancel, then read when the cancel proves nothing). Only what
 * intentReading proves is recorded. 'ended': the intent can take no more money (cancelled and stamped, or a
 * late success on a voided row, whose refund the fact queued); a new row may begin. 'confirmed': the provider
 * took this unfunded row's money, now held. 'unknown': anything else; nothing may replace the row yet.
 * S1b: `known` is an answer already read (a resumed intent the provider cancelled): no cancel, no second read.
 */
async function endEarlier(
  paymentId: string,
  payerId: string,
  known?: Awaited<ReturnType<typeof stripeGet>>
): Promise<'ended' | 'confirmed' | 'unknown'> {
  const row = await callerRow(paymentId, payerId);
  if (typeof row?.provider_ref !== 'string') return 'unknown';
  const ref = row.provider_ref;
  const path = `/v1/payment_intents/${encodeURIComponent(ref)}`;
  let answer = known ?? await stripe(`${path}/cancel`, { cancellation_reason: 'abandoned' });
  let reading = intentReading(ref, answer, known ? 'read' : 'cancel');
  if (reading.event === null && !known) {
    answer = await stripeGet(path);
    reading = intentReading(ref, answer, 'read');
  }
  // S1b (Gemini 4.1): an intent the provider is still settling proves nothing yet, but it is this row's
  // payment, as on a resume (isSettled): the app watches the ledger.
  const settling = reading.event === null && answer.ok && answer.body.id === ref &&
    (answer.body.status === 'processing' || answer.body.status === 'requires_capture');
  if (!settling && (reading.event === null || !(await recordFact(reading.event, paymentId)))) {
    console.error(`create-payment: earlier payment ${paymentId}: ${reading.answer}`);
    return 'unknown';
  }
  if (reading.state === 'canceled') {
    const stamped = await serviceRpc('record_intent_cancel', { p_payment_id: paymentId, p_final: true });
    return stamped.ok ? 'ended' : 'unknown';
  }
  // S1b (Gemini 3): the row as it is now, after the fact, never as it was read before the provider answered.
  const now = (await callerRow(paymentId, payerId))?.status;
  if (settling) return now === 'unfunded' ? 'confirmed' : 'unknown';
  if (now === 'voided' || now === 'failed') return 'ended';
  return typeof now === 'string' && now !== 'unfunded' ? 'confirmed' : 'unknown';
}

// SM-04: the one exit. An answer of 500 or more that leaves before the confirm call (the only call that
// can charge a card) charged nothing, and says so with `ambiguous: false`, keeping its status and
// headers. A 4xx answer, and every answer at or after the confirm call, leaves as it is.
Deno.serve(async (req) => {
  const charging = { now: false };
  const res = await createPayment(req, charging);
  if (res.status < 500 || charging.now) return res;
  const body = (await res.clone().json().catch(() => null)) as Record<string, unknown> | null;
  if (!body || typeof body !== 'object' || Array.isArray(body)) return res;
  return new Response(JSON.stringify({ ...body, ambiguous: false }), { status: res.status, headers: res.headers });
});

async function createPayment(req: Request, charging: { now: boolean }): Promise<Response> {
  const unset = notConfigured('create-payment', { SUPABASE_URL, PUBLISHABLE_KEY, SECRET_KEY, STRIPE_SECRET_KEY });
  if (unset) return unset;

  // lean K1: the caller, as the auth server reads the token. Everything below acts for caller.id.
  const caller = await verifiedUser(req, 'Sign in to protect a payment.', 'Could not start this payment. Try again.');
  if (caller instanceof Response) return caller;
  // B10 + active_account_rule: right after the auth server named the caller, before any other database
  // or provider call: an active account within its hourly limit, or the refusal (401, 429, 503).
  const denied = await refuseUnadmitted(serviceRpc, 'create-payment', caller.id);
  if (denied) return json({ error: denied.error }, denied.status);
  const auth = req.headers.get('Authorization') ?? '';

  let jobId = '';
  // R6c (D4): present → a tip; absent → the job payment. Validated before any
  // RPC call; the database, not this function, decides everything else.
  let tipAmountCents: number | null = null;
  // Idea 20: the opt-in (true / false / absent = leave the intent as it is) and Confirm.
  let saveCard: boolean | null = null;
  let useSavedCard = false;
  let savedCardId = '';
  try {
    const body = (await req.json()) as {
      jobId?: string;
      job_id?: string;
      tipAmountCents?: unknown;
      tip_amount_cents?: unknown;
      saveCard?: unknown;
      useSavedCard?: unknown;
      paymentMethodId?: unknown;
    };
    jobId = body.jobId ?? body.job_id ?? '';
    saveCard = typeof body.saveCard === 'boolean' ? body.saveCard : null;
    useSavedCard = body.useSavedCard === true;
    savedCardId = typeof body.paymentMethodId === 'string' ? body.paymentMethodId : '';
    const rawTip = body.tipAmountCents ?? body.tip_amount_cents;
    if (rawTip !== undefined && rawTip !== null) {
      if (typeof rawTip !== 'number' || !Number.isInteger(rawTip) || rawTip <= 0) {
        return json({ error: 'A tip must be a whole number of cents greater than zero.' }, 400);
      }
      tipAmountCents = rawTip;
    }
  } catch {
    return json({ error: 'Malformed request.' }, 400);
  }
  if (!jobId) return json({ error: 'A job is required.' }, 400);
  if (tipAmountCents != null && (saveCard != null || useSavedCard)) {
    return json({ error: 'A tip is paid in the sheet.' }, 400);
  }
  if (useSavedCard && !/^pm_[A-Za-z0-9_]+$/.test(savedCardId)) {
    return json({ error: 'Choose a saved card.' }, 400);
  }

  try {
    // --- 1. The database decides, as the caller ------------------------------
    // The caller's own token, the publishable key as apikey. begin_job_payment()
    // enforces the paymentsEnabled kill switch, that this user owns this job,
    // that a worker is assigned, and that an agreed amount exists — and it
    // returns the unfunded row, creating it if this is the first attempt.
    // With a tip amount, begin_tip_payment() decides instead — same token,
    // same key — and returns the unfunded TIP row (R6c, D4).
    // S1: one more round after endEarlier ended the row the database would not replace; S1b (Gemini 4.3):
    // two at most, so two earlier rows end in one tap.
    let payment: PaymentRow = {};
    let resumed: Awaited<ReturnType<typeof stripeGet>> | null = null;
    for (let round = 1; ; round++) {
      const begun = tipAmountCents != null
        ? await fetch(`${SUPABASE_URL}/rest/v1/rpc/begin_tip_payment`, {
            method: 'POST',
            headers: { apikey: PUBLISHABLE_KEY, Authorization: auth, 'Content-Type': 'application/json' },
            body: JSON.stringify({ p_job_id: jobId, p_amount_cents: tipAmountCents }),
          })
        : await fetch(`${SUPABASE_URL}/rest/v1/rpc/begin_job_payment`, {
        method: 'POST',
        headers: { apikey: PUBLISHABLE_KEY, Authorization: auth, 'Content-Type': 'application/json' },
        body: JSON.stringify({ p_job_id: jobId }),
      });

      if (!begun.ok) {
        // Its refusals were written in R4 to be read by a person. Pass the
        // message through rather than inventing one on top of it.
        const detail = (await begun.json().catch(() => ({}))) as { message?: string; hint?: string; details?: string };
        // S1: an earlier row whose intent may still take money; the provider answers first.
        if (detail.hint === 'earlier_payment_open') {
          const earlier = round < 3 && detail.details ? await endEarlier(detail.details, caller.id) : 'unknown';
          if (earlier === 'ended') continue;
          if (earlier === 'confirmed') return json({ paymentId: detail.details, confirmed: true });
          // S1b (Gemini 4.2): the refusal's own sentence; the earlier payment is still open.
          return json({ error: detail.message ?? 'The payment provider is unavailable right now.' }, 502);
        }
        const message = detail.message ?? 'Could not start this payment.';
        const status = begun.status >= 400 && begun.status < 500 ? begun.status : 500;
        console.error(`create-payment: ${tipAmountCents != null ? 'begin_tip_payment' : 'begin_job_payment'} ${begun.status}: ${message}`);
        return json({ error: message }, status);
      }

      payment = (await begun.json()) as PaymentRow;
      // S1 (P1-12): a resumed row's intent is read here (step 3 uses this answer); one the provider
      // cancelled is ended like an earlier row, never handed to the sheet.
      resumed = typeof payment.provider_ref === 'string' && payment.provider_ref
        ? await stripeGet(`/v1/payment_intents/${encodeURIComponent(payment.provider_ref)}`)
        : null;
      if (resumed?.ok && resumed.body.status === 'canceled') {
        if (round < 3 && payment.id && (await endEarlier(payment.id, caller.id, resumed)) === 'ended') continue;
        return json({ error: 'The payment provider is unavailable right now.' }, 502);
      }
      break;
    }
    const paymentId = payment.id ?? '';
    const userId = caller.id;
    const amount = payment.charge_amount_cents;

    if (!paymentId) {
      throw new Error('begin_job_payment returned no payment row');
    }
    // D1's sanity check. Not a fallback — a refusal.
    if (typeof amount !== 'number' || !Number.isInteger(amount) || amount <= 0) {
      console.error(`create-payment: payment ${paymentId} has no usable charge_amount_cents (${String(amount)})`);
      return json({ error: 'This payment has no amount to charge yet.' }, 409);
    }

    // --- 2. The customer, created once and reused forever --------------------
    const stored = await serviceRpc('get_payment_customer', { p_user_id: userId });
    if (!stored.ok) {
      throw new Error(`get_payment_customer failed: ${stored.status} ${(await stored.text()).slice(0, 200)}`);
    }
    let customerId = (await stored.json()) as string | null;

    if (!customerId) {
      // No email lookup: that would drag in the auth admin surface for a field
      // the provider does not need. The user id is the only metadata sent, and
      // no monetary field is sent at all.
      const created = await stripe(
        '/v1/customers',
        { 'metadata[user_id]': userId },
        `brazos-customer-${userId}`
      );
      if (!created.ok || typeof created.body.id !== 'string') {
        console.error(`create-payment: customer create ${created.status}: ${JSON.stringify(created.body).slice(0, 300)}`);
        return json({ error: 'The payment provider is unavailable right now.' }, 502);
      }
      // set_payment_customer returns the EFFECTIVE id: if another request
      // stored one first, that one comes back and this one is abandoned rather
      // than overwriting it.
      const persisted = await serviceRpc('set_payment_customer', {
        p_user_id: userId,
        p_customer_id: created.body.id,
      });
      if (!persisted.ok) {
        throw new Error(`set_payment_customer failed: ${persisted.status} ${(await persisted.text()).slice(0, 200)}`);
      }
      customerId = (await persisted.json()) as string;
    }

    // --- 3. The intent, for exactly what the ledger says ---------------------
    // metadata[payment_id] names the ledger row for a person reading Stripe.
    // apply_payment_event finds an intent, charge or refund event by the intent
    // id (provider_ref, attached below before the client secret leaves), never
    // by a label (R7-A1); a label finds only a transfer, and marks the app's own refund.
    // A2: a row that already names its intent is resumed from the provider and
    // never created again — the idempotency key lasts about 24 hours, and a POST
    // after that minted a second intent the ledger never named. If that read
    // (made in step 1, S1) fails, this request fails; it never falls back to a POST.
    const storedRef = typeof payment.provider_ref === 'string' ? payment.provider_ref : '';
    const intent = resumed ?? await stripe(
      '/v1/payment_intents',
      {
        amount: String(amount),
        currency: 'usd',
        customer: customerId,
        'metadata[payment_id]': paymentId,
      },
      `brazos-intent-${paymentId}`
    );
    if (!intent.ok || typeof intent.body.id !== 'string' || typeof intent.body.client_secret !== 'string') {
      console.error(`create-payment: intent ${intent.status}: ${JSON.stringify(intent.body).slice(0, 300)}`);
      return json({ error: 'The payment provider is unavailable right now.' }, 502);
    }
    // P-1: a resumed payment, job or tip (SM-03), whose intent the provider already settled (a lost sheet
    // answer, a late webhook) is never written again; every path gets the saved-card path's answer and the
    // webhook marks the row held.
    if (storedRef && isSettled(intent.body.status)) {
      return json({ paymentId, confirmed: true });
    }

    // --- 4. Record a new intent on the ledger row ----------------------------
    // attach_provider_ref only writes where provider_ref is still null, so a
    // retried call that got the same intent back cannot overwrite anything.
    if (!storedRef) {
      const attached = await serviceRpc('attach_provider_ref', {
        p_payment_id: paymentId,
        p_ref: intent.body.id,
      });
      if (!attached.ok) {
        throw new Error(`attach_provider_ref failed: ${attached.status} ${(await attached.text()).slice(0, 200)}`);
      }
      // S1 (R2): another request may have voided the row while this intent was made (a row with no intent
      // yet may be replaced). Such an intent is never handed out or confirmed; the drain cancels it
      // (intents_to_cancel offers the voided row it is attached to).
      const live = await fetch(`${SUPABASE_URL}/rest/v1/payments?id=eq.${encodeURIComponent(paymentId)}&select=status`, {
        headers: serviceHeaders(),
      });
      const rows = (live.ok ? await live.json().catch(() => null) : null) as unknown;
      if (!Array.isArray(rows) || (rows[0] as { status?: unknown } | undefined)?.status !== 'unfunded') {
        return json({ error: 'The payment provider is unavailable right now.' }, 502);
      }
    }
    const intentId = intent.body.id;

    // --- 5. Idea 20: the opt-in, and Confirm with the saved card -------------
    if (saveCard !== null && !useSavedCard) {
      // Applied every time, both ways: an empty string clears it when the customer turned it off.
      const wanted = saveCard ? 'off_session' : '';
      const updated = await stripe(`/v1/payment_intents/${encodeURIComponent(intentId)}`, { setup_future_usage: wanted });
      if (!updated.ok) {
        console.error(`create-payment: setup_future_usage ${updated.status}: ${JSON.stringify(updated.body).slice(0, 300)}`);
        return json({ error: 'The payment provider is unavailable right now.' }, 502);
      }
    }
    if (useSavedCard) {
      // The card the app named, and only if the provider says it is this caller's.
      const card = await stripeGet(`/v1/payment_methods/${encodeURIComponent(savedCardId)}`);
      if (!card.ok && card.status >= 500) {
        return json({ error: 'The payment provider is unavailable right now.' }, 502);
      }
      if (!card.ok || card.body.customer !== customerId || card.body.type !== 'card') {
        return json({ error: 'That card is no longer saved. Protect the payment in Checkout.', code: 'no_saved_card' }, 409);
      }
      // A15 (2026-10-03): THE KEY ROTATES ON A DECLINE. The provider caches a confirm's result
      // under its idempotency key for 24 hours, so a fixed key per payment and card replayed a
      // cached decline on every retry that day. Each failed confirm leaves a failed Charge on the
      // intent (latest_charge), so the key carries the id of the charge the intent had BEFORE this
      // attempt: a retry after a decline sends a genuinely new request, while a repeated tap of the
      // same attempt still shares its key. An unreadable intent keeps the fixed key — never a
      // random one, which would be no idempotency at all.
      const intentNow = await stripeGet(`/v1/payment_intents/${encodeURIComponent(intentId)}`);
      // A15 review: a SETTLED intent is never confirmed again. A retry that lost the first answer
      // (a dropped connection, a second tap after the first went through) would otherwise read the
      // successful charge as its "prior" charge, send a new key, and be refused by the provider for
      // an intent already succeeded. It gets the answer the first attempt got; the webhook marks the
      // row held exactly as before.
      const nowStatus = intentNow.ok ? intentNow.body.status : undefined;
      if (nowStatus === 'succeeded' || nowStatus === 'processing' || nowStatus === 'requires_capture') {
        return json({ paymentId, confirmed: true });
      }
      // A15 review 2 (2026-10-03): an intent the bank has already CHALLENGED is not confirmed again
      // either. requires_action — the bank wants the customer present — leaves no charge on the
      // intent, so a second tap would build the same key, read the provider's cached answer as a
      // fresh decline, and send the declined push again: enqueue_payment_declined's dedupe key is
      // stamped per call (20260930001200_hire_from_push.sql), so it went out on every tap. The push
      // went out when the challenge first arrived; this tap gets the same answer without it.
      if (nowStatus === 'requires_action') {
        return json({ error: 'Your card was declined. Protect the payment in Checkout.', declined: true }, 402);
      }
      // S1b (Gemini 5): an intent the provider cancelled since step 1 (its time to pay ended) is never
      // confirmed: nothing was charged, and the next tap begins again.
      if (nowStatus === 'canceled') {
        return json({ error: 'The payment provider is unavailable right now.' }, 502);
      }
      const priorCharge = intentNow.ok && typeof intentNow.body.latest_charge === 'string' ? intentNow.body.latest_charge : '';
      charging.now = true;
      const confirmed = await stripe(
        `/v1/payment_intents/${encodeURIComponent(intentId)}/confirm`,
        { payment_method: savedCardId, off_session: 'true', return_url: OFF_SESSION_RETURN_URL },
        `brazos-offsession-${paymentId}-${savedCardId}${priorCharge ? `-${priorCharge}` : ''}`
      );
      const status = confirmed.body.status;
      if (confirmed.ok && (status === 'succeeded' || status === 'processing' || status === 'requires_capture')) {
        // The webhook marks the row held, exactly as after the sheet; the app watches the ledger.
        return json({ paymentId, confirmed: true });
      }
      const failure = confirmed.body.error as { type?: string; code?: string; decline_code?: string } | undefined;
      console.error(`create-payment: off-session confirm ${confirmed.status}: ${failure?.type ?? ''} ${failure?.code ?? String(status)}`);
      // A card decline — or a bank that wants the customer present — is the customer's to settle in
      // Checkout, and the push that opens it goes out in case they have already left the app.
      const declined =
        confirmed.status === 402 ||
        failure?.type === 'card_error' ||
        (confirmed.ok && (status === 'requires_payment_method' || status === 'requires_action'));
      if (declined) {
        await serviceRpc('enqueue_payment_declined', { p_payment_id: paymentId }).catch(() => null);
        return json({ error: 'Your card was declined. Protect the payment in Checkout.', declined: true }, 402);
      }
      // Anything else is the provider's. When the outcome is unknown, the app watches the ledger.
      // S1 (P1-10): a 2xx that is neither a success nor a decline (a cut body) is unknown too.
      const ambiguous = confirmed.ok || confirmed.status >= 500 || failure?.code === 'payment_intent_unexpected_state';
      return json({ error: 'The payment provider is unavailable right now.', ambiguous }, 502);
    }

    // --- 7. The ephemeral key, for the sheet alone ---------------------------
    // No idempotency key here on purpose: this key is short-lived and a replay
    // must mint a fresh one, not return an expired one.
    const ephemeral = await stripe(
      '/v1/ephemeral_keys',
      { customer: customerId },
      undefined,
      STRIPE_VERSION
    );
    if (!ephemeral.ok || typeof ephemeral.body.secret !== 'string') {
      console.error(`create-payment: ephemeral key ${ephemeral.status}: ${JSON.stringify(ephemeral.body).slice(0, 300)}`);
      return json({ error: 'The payment provider is unavailable right now.' }, 502);
    }

    // Only what the client needs. Never the API key, never the whole intent,
    // and never an amount — the client reads that from the database.
    return json({
      paymentId,
      customerId,
      clientSecret: intent.body.client_secret,
      ephemeralKeySecret: ephemeral.body.secret,
    });
  } catch (err) {
    console.error('create-payment: unhandled', err);
    return json({ error: 'Could not start this payment.' }, 500);
  }
}
