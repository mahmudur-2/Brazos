import { supabase } from './supabase';
import { formatBudget } from './jobs';

/**
 * The money ledger's client types and reads (BRAZOS_MASTER_PLAN.md §G/§H.3).
 *
 * A payment is created by the card checkout and stops at `held`. No client
 * call moves a payment past `held`: release is the customer's approval or the
 * auto-release clock, both in the database.
 *
 * Writes go through the payment ADAPTER (lib/adapters/payments.ts), never
 * from screens, and land in SECURITY DEFINER RPCs — payments carries SELECT
 * for its two parties and nothing else (phase50). Reads here are plain RLS
 * table reads: payer or payee, enforced by the database.
 *
 * The pure predicates (isHeld, isReleased, isReleaseRequested,
 * canOfferJobFunding) live in lib/paymentRules.ts (R6a, D24) so the node
 * suite executes them; they are re-exported here so no importer changed.
 */

export {
  canOfferJobFunding,
  isCancellationFeeKept,
  isHeld,
  isRefundQueued,
  isReleased,
  isReleaseRequested,
} from './paymentRules';

/**
 * Mirrors the Postgres payment_status enum as Phase 5 writes it — §H.3's
 * vocabulary, the same union StatusPill/MoneyText transcribed in Phase 1.
 * The live enum also carries a legacy 'pending' label from the pre-repo
 * scaffold era; the table had zero rows when phase50 extended it, nothing
 * writes that label, and it is excluded here so no screen can render a
 * payment state §H.3 does not define.
 */
export type PaymentStatus =
  | 'unfunded'
  | 'authorized'
  | 'held'
  | 'released'
  | 'paid_out'
  | 'failed'
  | 'voided'
  | 'refunded'
  | 'partially_refunded';

/** Mirrors the Postgres payment_kind enum. Phase 5 writes only job_payment;
 *  tip is Phase 10's review-time flow. */
export type PaymentKind = 'job_payment' | 'tip';

export type Payment = {
  id: string;
  job_id: string;
  /** The accepted job_offers row this payment funds — money's audit link back
   *  to the negotiation that produced it. */
  offer_id: string | null;
  payer_id: string;
  payee_id: string;
  kind: PaymentKind;
  /** The agreed price — what the worker's payout is computed from. */
  amount_cents: number;
  /** What the platform keeps from amount_cents: the ledger's own figure. The
   *  worker's take is amount_cents - platform_fee_cents, read off the row,
   *  never computed from a client rate (D10). */
  platform_fee_cents: number;
  /** 'stripe' for every row the app writes. */
  provider: string;
  provider_ref: string | null;
  status: PaymentStatus;
  authorized_at: string | null;
  held_at: string | null;
  /** When the row left held for released (phase51): transfer.created stamps
   *  it. A tip is held once its card is charged and released only when its
   *  transfer lands, like a job payment (B1, 20261111000000). Null until then. */
  released_at: string | null;
  /** Why the release was asked for, written with release_requested_at: 'approved' = the
   *  customer approved the work; 'auto_approved' = auto_release_due_payments (scheduled every
   *  10 minutes) found the review window over; 'cancellation_fee' = a late cancellation's fee;
   *  'dispute_resolved' = a dispute's decision. Null for tips and rows with no release asked. */
  release_reason: 'approved' | 'auto_approved' | 'cancellation_fee' | 'dispute_resolved' | null;
  /** Reserved: the ledger stops at released (payout.paid is unhandled), so
   *  nothing writes this today. */
  paid_out_at: string | null;
  created_at: string;
  updated_at: string;
  // --- R6a (D12): the stripe ledger's figures. Every one optional/nullable so
  // an older row that never carried them still parses. ---
  /** The customer's ALL-IN total — agreed price + protection fee + tax. The
   *  headline everywhere the customer is shown what they pay (D13). */
  charge_amount_cents?: number | null;
  /** The customer's protection fee, part of charge_amount_cents. */
  customer_fee_cents?: number | null;
  /** Tax on the charge; shown only when non-zero. */
  tax_cents?: number | null;
  /** An unfunded stripe row's funding window; a lapsed one is never extended
   *  (D9, D14). */
  funding_due_at?: string | null;
  /** D23: set by release_job_payment / auto_release_due_payments on a stripe
   *  row while its status stays held — approved, payout pending. A charged
   *  tip gets it from apply_payment_event at payment_intent.succeeded: a tip
   *  needs no approval (B1). */
  release_requested_at?: string | null;
  /** What release requested be transferred to the worker. */
  transfer_cents?: number | null;
  refund_cents?: number | null;
  refund_reason?: string | null;
  /** Pack 1, F2: when the provider failed a refund of this row (refund.failed); cleared when the
   *  owner records that it was arranged another way (resolve_refund_failure). Read through
   *  job_payment_state and PAYMENT_COLUMNS. */
  refund_failed_at?: string | null;
  /** Pack 1, P3: when the owner recorded that arrangement (resolve_refund_failure). */
  refund_arranged_at?: string | null;
  /** Codex R8-A1: not a column. The database's answer (my_payouts_on_their_way) that the worker's
   *  payout of this row is on its way, put on the row by the read that fetched it (withPayoutFact);
   *  a read that does not ask writes false. lib/paymentRules.ts isPayoutOnItsWay reads it. */
  payoutOnItsWay: boolean;
  /** S6 (root C): not columns. job_payment_facts, put on its own row by fetchJobPaymentState;
   *  undefined when not asked or the read failed (each reader then keeps its rule before S6).
   *  issueReportable: the customer may report an issue now (until the transfer starts).
   *  cardDispute: a card dispute open, or one lost. netTransferredCents: the transfers less what was
   *  taken back (null before any transfer). S6b: reviewHold: the finished job's payment waits for a
   *  Brazos review (customer_suspended_hold; it says neither why nor who). */
  issueReportable?: boolean;
  cardDispute?: 'open' | 'lost' | null;
  netTransferredCents?: number | null;
  reviewHold?: boolean;
};

/** A payments row as the database returns it, before the payout fact is put on it. */
export type PaymentColumns = Omit<Payment, 'payoutOnItsWay'>;

/**
 * R6c (D7): THE one place the worker's take is derived from a ledger row —
 * amount_cents − platform_fee_cents, both read off the row, no rate anywhere.
 * Tips carry platform_fee_cents = 0 (enforce_tip_ceiling), so a tip's take is
 * its full amount. Every worker-facing
 * "yours" figure — Earnings' buckets and rows, the worker's job card — calls
 * this; nothing else on the client subtracts a fee.
 */
export function workerTakeCents(row: Pick<Payment, 'amount_cents' | 'platform_fee_cents'>): number {
  return row.amount_cents - row.platform_fee_cents;
}

/**
 * n5 (2026-09-04): the bid composer's take-home line, from a quote_job_price()
 * row and nothing else. `worker_receives_cents` is shown AS RETURNED — no
 * rate, no subtraction, no client arithmetic (R6a D10 stands). A missing
 * quote, or a figure that is not a non-negative integer, is null: unknown is
 * never rendered as a number. formatBudget is the one money formatter.
 */
export function workerTakeLine(
  quote: Pick<JobPriceQuote, 'worker_receives_cents'> | null | undefined
): string | null {
  if (!quote) return null;
  const cents = quote.worker_receives_cents;
  if (!Number.isInteger(cents) || cents < 0) return null;
  return `You get ${formatBudget(cents)} after the fee`;
}

/**
 * R6c (D7): the "Protection fee" line of the worker’s breakdown — the
 * customer's protection fee plus the worker-side fee, both read off the row.
 * A sum of two ledger columns, beside workerTakeCents and nowhere else; the
 * rates that produced each live in the database's fee_schedule.
 */
export function brazosFeeCents(
  row: Pick<Payment, 'platform_fee_cents' | 'customer_fee_cents'>
): number {
  return row.platform_fee_cents + (row.customer_fee_cents ?? 0);
}

/**
 * THERE IS NO CLIENT FEE CONSTANT (R6a, D10). PLATFORM_FEE_RATE and its two
 * helpers stood in for a schedule that did not exist; the real schedule now
 * lives in the database — quote_job_price() before a ledger row exists, the
 * row's own charge_amount_cents / customer_fee_cents / tax_cents /
 * platform_fee_cents once it does — and every figure the app shows is read
 * from one of those two places. Job details once quoted a worker LESS than
 * the ledger paid them from a second local rate; with no client arithmetic
 * left, that disagreement is unrepresentable.
 */

const PAYMENT_COLUMNS =
  'id, job_id, offer_id, payer_id, payee_id, kind, amount_cents, platform_fee_cents, provider, provider_ref, status, authorized_at, held_at, released_at, release_reason, paid_out_at, created_at, updated_at, charge_amount_cents, customer_fee_cents, tax_cents, funding_due_at, release_requested_at, transfer_cents, refund_cents, refund_reason, refund_failed_at, refund_arranged_at';

/**
 * quote_job_price(p_amount_cents)'s row — the ONLY price arithmetic in the
 * marketplace (D-4). Read before a ledger row exists (D11, D22); once a row
 * exists its own charge_amount_cents / customer_fee_cents / tax_cents replace
 * the quote.
 */
export type JobPriceQuote = {
  job_price_cents: number;
  customer_fee_cents: number;
  tax_cents: number;
  total_cents: number;
  worker_fee_cents: number;
  worker_receives_cents: number;
};

const QUOTE_FIELDS: (keyof JobPriceQuote)[] = [
  'job_price_cents',
  'customer_fee_cents',
  'tax_cents',
  'total_cents',
  'worker_fee_cents',
  'worker_receives_cents',
];

const QUOTE_INCOMPLETE = 'The price could not be worked out right now. Try again.';

/**
 * The all-in price for an agreed amount, from the database's own schedule.
 * authenticated may execute it; the second parameter defaults server-side.
 * The result is validated field by field — a missing figure is an error,
 * never a number this client makes up.
 */
export async function quoteJobPrice(
  amountCents: number
): Promise<{ data: JobPriceQuote | null; error: { message: string } | null }> {
  const { data, error } = await supabase.rpc('quote_job_price', { p_amount_cents: amountCents });
  if (error) return { data: null, error: { message: error.message } };
  const row = (Array.isArray(data) ? data[0] : data) as Record<string, unknown> | null | undefined;
  if (!row || typeof row !== 'object') return { data: null, error: { message: QUOTE_INCOMPLETE } };
  const quote: Partial<JobPriceQuote> = {};
  for (const field of QUOTE_FIELDS) {
    const value = row[field];
    if (typeof value !== 'number' || !Number.isFinite(value)) {
      return { data: null, error: { message: QUOTE_INCOMPLETE } };
    }
    quote[field] = value;
  }
  return { data: quote as JobPriceQuote, error: null };
}

/**
 * The job's active job_payment row, or null when checkout has not run.
 * RLS returns it only to the payer (customer) and payee (hired worker), so a
 * null on someone else's job is indistinguishable from "no payment" — which
 * is exactly what an outsider is entitled to know.
 */
export async function fetchJobPayment(jobId: string) {
  const { data, error } = await supabase
    .from('payments')
    .select(PAYMENT_COLUMNS)
    .eq('job_id', jobId)
    .eq('kind', 'job_payment')
    .not('status', 'in', '(failed,voided)')
    .maybeSingle();

  // Codex R8-A1: the checkout reads do not ask the payout fact; no payout sentence reads this row.
  return { data: data ? { ...(data as PaymentColumns), payoutOnItsWay: false } : null, error };
}

/**
 * Codex R5-A4: the job's failed or voided row of this kind whose refund failed at the provider
 * or was then made another way (a late charge on a voided row is refunded in full,
 * funded_after_void, and that refund can fail). fetchJobPayment and fetchJobTip read only the
 * active row, so without this read the customer never sees it. Same RLS and columns as those
 * reads; at most one row, so it never competes with the active-row selection. Codex R6-A2: a
 * failure still open (refund_failed_at set) comes before arranged history, then the newest.
 */
export async function fetchJobRefundIssue(jobId: string, kind: 'job_payment' | 'tip' = 'job_payment') {
  const { data, error } = await supabase
    .from('payments')
    .select(PAYMENT_COLUMNS)
    .eq('job_id', jobId)
    .eq('kind', kind)
    .in('status', ['failed', 'voided'])
    .or('refund_failed_at.not.is.null,refund_arranged_at.not.is.null')
    .order('refund_failed_at', { ascending: false, nullsFirst: false })
    .order('created_at', { ascending: false })
    .limit(1)
    .maybeSingle();

  // Codex R8-A1: a failed or voided row is never on its way.
  return { data: data ? { ...(data as PaymentColumns), payoutOnItsWay: false } : null, error };
}

/**
 * Codex R8-A1: THE payout fact, from the database: the ids of the caller's own payments whose payout
 * is on its way (my_payouts_on_their_way: in transfers_due, or a transfer whose send began and whose
 * result is not recorded). A failed read, or a database without the function, is an empty set: say
 * less, never block the row it sits beside.
 */
export async function fetchPayoutsOnTheirWay(): Promise<ReadonlySet<string>> {
  try {
    const { data, error } = await supabase.rpc('my_payouts_on_their_way');
    if (error || !Array.isArray(data)) return new Set();
    return new Set(data.filter((id): id is string => typeof id === 'string'));
  } catch {
    return new Set();
  }
}

/**
 * Codex R8-A1: the fact on the row it was read beside. The row and the fact are two reads, so the fact
 * holds only on a row that was approved when it was read: every row the database names carries
 * release_requested_at, and an approval landing between the two reads must not show "on its way"
 * beside a row that still reads as unapproved.
 */
export function withPayoutFact<R extends PaymentColumns>(row: R, onTheirWay: ReadonlySet<string>): R & { payoutOnItsWay: boolean } {
  return { ...row, payoutOnItsWay: onTheirWay.has(row.id) && !!row.release_requested_at };
}

/**
 * The same active job_payment row, read through job_payment_state(), which
 * returns it with the server-only columns empty. It runs no release clock:
 * auto_release_due_payments is scheduled every 10 minutes
 * (20261112000100_schedules_loud.sql). The lifecycle surfaces use THIS.
 */
export async function fetchJobPaymentState(jobId: string) {
  // Codex R8-A1: the payout fact beside the row, in parallel. S6: and job_payment_facts.
  const [{ data, error }, onTheirWay, facts] = await Promise.all([
    supabase.rpc('job_payment_state', { p_job_id: jobId }),
    fetchPayoutsOnTheirWay(),
    fetchJobPaymentFacts(jobId),
  ]);

  // The RPC returns NULL (not an error) when checkout never ran. PostgREST
  // serialises that as a row of nulls or nothing depending on version, so
  // key off the id.
  const row = (data ?? null) as PaymentColumns | null;
  if (!row || !row.id) return { data: null, error };
  const withFact = withPayoutFact(row, onTheirWay);
  // S6: the facts hold only for the row they name; any other answer leaves them unknown.
  if (!facts || facts.payment_id !== row.id) return { data: withFact, error };
  const cardDispute: Payment['cardDispute'] = facts.card_dispute === 'open' ? 'open' : facts.card_dispute === 'lost' ? 'lost' : null;
  return {
    data: {
      ...withFact,
      issueReportable: facts.issue_reportable === true,
      cardDispute,
      netTransferredCents: typeof facts.net_transferred_cents === 'number' ? facts.net_transferred_cents : null,
      reviewHold: facts.review_hold === true,
    },
    error,
  };
}

type JobPaymentFacts = {
  payment_id?: unknown;
  issue_reportable?: unknown;
  card_dispute?: unknown;
  net_transferred_cents?: unknown;
  review_hold?: unknown;
};

/** S6 (root C): job_payment_facts(job), or null when the read fails in any way (never a guess). */
async function fetchJobPaymentFacts(jobId: string): Promise<JobPaymentFacts | null> {
  try {
    const { data, error } = await supabase.rpc('job_payment_facts', { p_job_id: jobId });
    if (error || !data || typeof data !== 'object') return null;
    return data as JobPaymentFacts;
  } catch {
    return null;
  }
}

/**
 * What the hub's bucketing needs of each job's active payment: the status,
 * plus (D23) whether release was requested and which provider wrote the row,
 * so an approved stripe job buckets as closed rather than review.
 */
export type PaymentStatusSummary = Pick<
  Payment,
  'status' | 'release_requested_at' | 'provider' | 'refund_failed_at' | 'refund_arranged_at'
>;

/**
 * The active job_payment STATUS for each of a list of jobs, in one query —
 * the My Jobs hub's bucketing read (Review means completed + held). Same
 * filters as fetchJobPayment; RLS scopes rows to payer/payee, and every job
 * the hub lists has the viewer as one of the two, so nothing extra leaks.
 *
 * This is a plain table read, one query for the whole list
 * (job_payment_state() is one job per call). A stripe row buckets as closed
 * once release_requested_at is set (D23).
 */
export async function fetchJobPaymentStatusesByJobIds(jobIds: string[]) {
  if (jobIds.length === 0) {
    return { data: {} as Record<string, PaymentStatusSummary>, error: null };
  }

  const { data, error } = await supabase
    .from('payments')
    .select('job_id, status, release_requested_at, provider, refund_failed_at, refund_arranged_at')
    .in('job_id', jobIds)
    .eq('kind', 'job_payment')
    .not('status', 'in', '(failed,voided)');

  const byJob: Record<string, PaymentStatusSummary> = {};
  for (const row of (data ?? []) as {
    job_id: string;
    status: PaymentStatus;
    release_requested_at: string | null;
    provider: string;
    refund_failed_at: string | null;
    refund_arranged_at: string | null;
  }[]) {
    byJob[row.job_id] = {
      status: row.status,
      release_requested_at: row.release_requested_at ?? null,
      provider: row.provider,
      // Codex R11-A2: the release sentences ask isRefundFailureRecorded (lib/jobLifecycle.ts).
      refund_failed_at: row.refund_failed_at ?? null,
      refund_arranged_at: row.refund_arranged_at ?? null,
    };
  }
  return { data: byJob, error };
}

/**
 * R6c (D3): the tip poll's terminal branches, decided from one read of the tip
 * row — the tip's mirror of stripeRules' classifyCheckoutPoll:
 *   'charged'  — payment_intent.succeeded landed: the card was charged and the
 *                tip is held, already queued for transfer to the worker
 *                (release_requested_at and transfer_cents set at once, B1). The
 *                poll's success — but the tip is on its way, not yet sent.
 *   'released' — the transfer landed (transfer.created), or, swept later,
 *                paid_out: the tip reached the worker. Also success.
 *   'gone'     — fetchJobTip filters failed and voided, so a row that was
 *                seen and now reads null is the failed/voided signal; a row
 *                that reads failed or voided outright says the same thing.
 *   'pending'  — anything else (unfunded). Keep polling until the deadline;
 *                the deadline is the screen's own branch, not a state here.
 *
 * `seen` starts true from the paymentId create-payment returned — a row that
 * never existed is not "gone", it is not yet there.
 */
export type TipPollState = 'charged' | 'released' | 'gone' | 'pending';

export function classifyTipPoll({
  status,
  seen,
}: {
  status: string | null | undefined;
  seen: boolean;
}): TipPollState {
  if (status === 'held') return 'charged';
  if (status === 'released' || status === 'paid_out') return 'released';
  if (status === 'failed' || status === 'voided') return 'gone';
  if (status == null) return seen ? 'gone' : 'pending';
  return 'pending';
}

/**
 * The job's tip row (kind='tip'), or null when none was given. Same RLS as
 * the job payment: only the two parties can see it.
 */
export async function fetchJobTip(jobId: string) {
  // Codex R8-A1: the payout fact beside the row, in parallel.
  const [{ data, error }, onTheirWay] = await Promise.all([
    supabase
      .from('payments')
      .select(PAYMENT_COLUMNS)
      .eq('job_id', jobId)
      .eq('kind', 'tip')
      .not('status', 'in', '(failed,voided)')
      .maybeSingle(),
    fetchPayoutsOnTheirWay(),
  ]);

  return { data: data ? withPayoutFact(data as PaymentColumns, onTheirWay) : null, error };
}

/**
 * A2 (P8-07): one tip attempt by its own payment id, in any status, so the tip status check reports
 * this attempt and never another phone's newer tip on the same job (a failed or voided row reads as
 * gone in classifyTipPoll).
 */
export async function fetchTipById(paymentId: string) {
  const [{ data, error }, onTheirWay] = await Promise.all([
    supabase.from('payments').select(PAYMENT_COLUMNS).eq('id', paymentId).eq('kind', 'tip').maybeSingle(),
    fetchPayoutsOnTheirWay(),
  ]);

  return { data: data ? withPayoutFact(data as PaymentColumns, onTheirWay) : null, error };
}

// ---------------------------------------------------------------------------
// R6c (D1) — payouts: the worker's payout state, in the vocabulary
// 20260915000000_connect_onboarding.sql speaks and HANDOFF.md R5b "FOR R6"
// contracts. Status truth is on-demand: my_payouts_status() is the cheap read
// of the STORED state; connect-status (lib/payments/stripe.ts) is the refresh
// that asks the provider and moves it. Nothing here claims a state the
// database does not hold.
// ---------------------------------------------------------------------------

/** The four app-facing payout states, exactly as payment_accounts.payouts_status stores them. */
export const PAYOUTS_STATUSES = Object.freeze(['none', 'action_needed', 'under_review', 'enabled'] as const);

export type PayoutsStatus = (typeof PAYOUTS_STATUSES)[number];

export function isPayoutsStatus(value: unknown): value is PayoutsStatus {
  return typeof value === 'string' && (PAYOUTS_STATUSES as readonly string[]).includes(value);
}

/** What the payouts screen renders for each state — the R5b contract, verbatim
 *  where it names a string. `cta` is the one button; null means no call to
 *  action. `refresh` is whether a refresh is the thing to offer instead. No
 *  sentence here says "verified" or claims identity — payouts_enabled is not
 *  identity verification. */
export type PayoutsView = {
  headline: string;
  body: string;
  cta: 'Set up payouts' | 'Finish setting up payouts' | null;
  refresh: boolean;
};

const PAYOUTS_VIEWS: Record<PayoutsStatus, PayoutsView> = {
  none: {
    headline: 'Payouts aren’t set up yet',
    body: 'Set up payouts to receive what you earn. It’s a short setup in your browser, and you’re brought back here when it’s done.',
    cta: 'Set up payouts',
    refresh: false,
  },
  action_needed: {
    headline: 'Payout setup isn’t finished',
    body: 'Something is still needed before payouts can start. Pick up where you left off — the setup resumes in your browser.',
    cta: 'Finish setting up payouts',
    refresh: false,
  },
  under_review: {
    headline: 'Payouts under review',
    body: 'Nothing more is needed from you right now. The review finishes on its own — tap Refresh to check.',
    cta: null,
    refresh: true,
  },
  enabled: {
    headline: 'Payouts are set up',
    body: 'Approved payments are transferred to you on the provider’s schedule. There is nothing to trigger here.',
    cta: null,
    refresh: false,
  },
};

/** The status → CTA mapping (R5b "The four status strings and the payouts CTA"). */
export function payoutsCta(status: PayoutsStatus): PayoutsView {
  return PAYOUTS_VIEWS[status];
}

/**
 * n4b (2026-09-05): the one sentence Payouts says when an APPROVED payment is
 * waiting on the worker's own setup. Codex R8-A1: a payment whose payout is on
 * its way (the database's fact, payoutOnItsWay — lib/paymentRules.ts
 * isPayoutOnItsWay reads the same field; this module re-exports the rules
 * without binding them) — and process-settlements sends nothing to a payee
 * whose payment_accounts.payouts_enabled is false, which is every status but
 * 'enabled'. Never "paid", never "released": the transfer has not landed. A
 * null status is unknown, and unknown says nothing.
 */
export const PAYOUT_SETUP_NOTICE =
  'An approved payment is waiting on your payout setup before it can be sent to you.';

export function payoutSetupNotice(
  status: PayoutsStatus | null,
  rows: ReadonlyArray<Pick<Payment, 'payoutOnItsWay'>>
): string | null {
  if (status === null || status === 'enabled') return null;
  return rows.some((row) => row.payoutOnItsWay === true) ? PAYOUT_SETUP_NOTICE : null;
}

export const PAYOUTS_STATUS_UNREADABLE = 'Your payout status could not be read right now. Try again.';

// The cheap read itself — my_payouts_status() — lives in
// lib/payments/stripe.ts beside the two connect calls: payouts exist on the
// card path only, and this module's contract (tests/payouts.test.mjs)
// is that it calls no RPC on a payout path at all. It validates through
// validatePayoutsStatusResponse() below, so the shape rule is written once.

/** connect-onboarding's 200 body: the STORED status at the time of the call and the single-use hosted link. */
export type PayoutsOnboarding = { status: PayoutsStatus; url: string };

export const PAYOUTS_RESPONSE_MALFORMED =
  'The payout setup could not be started right now. Nothing changed — try again.';

/** Validated field by field — a missing or malformed link is an error, never a page this client guesses. */
export function validatePayoutsOnboardingResponse(payload: unknown): {
  data: PayoutsOnboarding | null;
  error: { message: string } | null;
} {
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
    return { data: null, error: { message: PAYOUTS_RESPONSE_MALFORMED } };
  }
  const { status, url } = payload as Record<string, unknown>;
  if (!isPayoutsStatus(status) || typeof url !== 'string' || !url.startsWith('https://')) {
    return { data: null, error: { message: PAYOUTS_RESPONSE_MALFORMED } };
  }
  return { data: { status, url }, error: null };
}

/** connect-status's 200 body: `{"status":"…"}` — the state the provider was just asked for, now stored. */
export function validatePayoutsStatusResponse(payload: unknown): {
  data: PayoutsStatus | null;
  error: { message: string } | null;
} {
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
    return { data: null, error: { message: PAYOUTS_STATUS_UNREADABLE } };
  }
  const { status } = payload as Record<string, unknown>;
  if (!isPayoutsStatus(status)) return { data: null, error: { message: PAYOUTS_STATUS_UNREADABLE } };
  return { data: status, error: null };
}

/**
 * The fee terms the hire was quoted under (job_agreements; both parties can
 * read it). Null when there is no snapshot — a job hired before agreements
 * existed — in which case the cancel preview says nothing about a figure.
 */
export async function fetchCancelTerms(jobId: string) {
  const { data, error } = await supabase
    .from('job_agreements')
    // The whole snapshot row: the fee columns are read by lib/paymentRules.ts customerCancelPreview,
    // never named in this module (tests/jobCompletions.test.mjs keeps a rate out of it).
    .select('*')
    .eq('job_id', jobId)
    .maybeSingle();
  return { data: data ?? null, error };
}
