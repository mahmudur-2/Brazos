import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ActivityIndicator,
  Platform,
  Pressable,
  RefreshControl,
  ScrollView,
  StyleSheet,
  Text,
  View,
} from 'react-native';
import { PressScale } from '../components/PressScale';
import { KeyboardAvoid } from '../components/KeyboardAvoid';
import { RemoteImage } from '../components/RemoteImage';
import { SafeAreaView } from 'react-native-safe-area-context';
import {
  useFocusEffect,
  useNavigation,
  useRoute,
  type RouteProp,
} from '@react-navigation/native';
import { Ionicons } from '@expo/vector-icons';
import { CategoryGlyph } from '../components/CategoryGlyph';
import { AvatarPressable } from '../components/AvatarPressable';
import { Button } from '../components/Button';
import { Card } from '../components/Card';
import {
  acceptOfferConfirmMessage,
  acceptOfferConfirmText,
  acceptOfferConfirmTitle,
  firstNameOf,
  declineOfferActionLabel,
  declineOfferConfirmTitle,
} from '../lib/offerCopy';
import { OfferCard, offerActionInset } from '../components/OfferCard';
import { EntranceView } from '../components/EntranceView';
import { entranceSlot, useEntered } from '../hooks/useEntrance';
import { ConfirmDialog } from '../components/ConfirmDialog';
import { HeldPulse, ReleasedTick } from '../components/MoneyMoment';
import { JobOwnerActions } from '../components/JobOwnerActions';
import { JobProgress } from '../components/JobProgress';
import { JobVideo } from '../components/JobVideo';
import { PhotoViewer } from '../components/PhotoViewer';
import { ReviewSection } from '../components/ReviewSection';
import { ScreenHeader } from '../components/ScreenHeader';
import { SegmentedControl } from '../components/SegmentedControl';
import { StatusBadge } from '../components/StatusBadge';
import { useAuth } from '../hooks/useAuth';
import { useJobOffers } from '../hooks/useJobOffers';
import { useOwnedJobDetail } from '../hooks/useJobDetail';
import { useFocusedPoll } from '../hooks/useFocusedPoll';
import { fetchProfileById, type Profile } from '../lib/profiles';
import { invalidateJobs } from '../lib/queryClient';
import {
  canOfferJobFunding,
  fetchCancelTerms,
  fetchJobPaymentState,
  fetchJobRefundIssue,
  isCancellationFeeKept,
  isHeld,
  isRefundQueued,
  isReleased,
  isReleaseRequested,
  quoteJobPrice,
  type JobPriceQuote,
  type Payment,
} from '../lib/payments';
import {
  BOOKED_TIME_PASSED,
  canOfferIssueReport,
  cancelFeeLimitCents,
  customerCancelPreview,
  customerChargeCents,
  isPayoutOnItsWay,
  isRefundArranged,
  isRefundFailed,
  jobWindowOver,
} from '../lib/paymentRules';
import { paymentsMode } from '../lib/adapters/payments';
import { customerCancelConfirm, paymentEyebrow } from '../lib/moneyCopy';
import { cardLabel, listSavedCards, type SavedCard } from '../lib/paymentMethods';
import { fetchRemoteConfig } from '../lib/remoteConfig';
import { fetchMyReviewedJobIds } from '../lib/reviews';
import { DISPUTE_REASON_LABELS, fetchOpenJobDispute, type JobDispute } from '../lib/disputes';
import { MoneyText } from '../ui/primitives/MoneyText';
import { FloatingAction, useScrollClearance } from '../ui/primitives';
import { alertAsync, confirmAsync } from '../lib/dialog';
import { RepeatNote } from '../components/RepeatNote';
import { useJobSeries } from '../hooks/useJobSeries';
import { stopJobSeries } from '../lib/jobSeries';
import { userMessage } from '../lib/errorMessage';
import { goBackOrHome, navigateAcrossTabs } from '../lib/navigationRef';
import {
  acceptOffer,
  countersRemaining,
  declineOffer,
  isOfferActionableBy,
  type OfferWithWorker,
} from '../lib/offers';
import { CounterOfferSheet } from './CounterofferScreen';
import { ApproveOrDispute } from './ApproveOrDisputeScreen';
import {
  BID_SORT_CHIPS,
  compareWorkerFromSummary,
  sortBidsForChip,
  type BidSortChip,
} from '../lib/compareBids';
import { jobStage } from '../lib/jobStage';
import {
  deriveJobLifecycle,
  jobPillLabel,
  myJobsNextAction,
  releaseAtLabel,
  isRefundFailureRecorded,
  releaseDeadlineMs,
  trackStepIndex,
} from '../lib/jobLifecycle';
import {
  arrivalWindowLabel,
  budgetRangeLabel,
  cancelJobWithinFee,
  categoryAccent,
  completionPhotosOf,
  completionVideosOf,
  fetchJobLocation,
  fetchRehirableWorkerIds,
  formatBudget,
  formatPendingBidCount,
  hasBudget,
  JOB_CATEGORY_ICONS,
  JOB_CATEGORY_LABELS,
} from '../lib/jobs';
import type { MyJobsStackNavigation, MyJobsStackParamList } from '../lib/navigation';
import {
  EYEBROW_TYPE,
  emeraldColorsFor,
  fonts,
  radius,
  spacing,
  themedStyles,
  typographyFor,
  litCardStyle,
  useThemeColors,
  type ColorPalette,
  screenGround,
  textLine,
  textScale,
  touchSlop,
  wellStyle,
  withAlpha,
} from '../lib/theme';
import { formatTimeAgo } from '../lib/time';
import { serverNowMs } from '../lib/serverClock';
import { Announce } from '../hooks/useAnnounce';
import { STATE_COPY } from '../ui/templates/ScreenStates';

export function ClientJobDetailScreen() {
  const { palette: colors, isDark } = useThemeColors();
  const styles = stylesFor(colors);
  // RUN T2 (C7) — THE CUSTOMER'S JOB PAGE, ITS OWN FIVE. Each falls back to
  // the value this file drew before the dial existed, spelled here and nowhere
  // else; the four token-backed ones take the `theme.*` scale this file
  // imports spacing/radius from.
  const jobHeroPadding = spacing.xl;
  const jobHeroRadius = radius.xl;
  const contentPaddingX = spacing.lg;
  const contentGap = spacing.lg;
  const iconCircleSize = 36;
  // emerald(3): the floating pill's real footprint. This is the "Job & bids"
  // surface the device pass caught scrolling under it.
  const navClearance = useScrollClearance();
  const emeraldColors = emeraldColorsFor(colors);
  const navigation = useNavigation<MyJobsStackNavigation>();
  const { params } = useRoute<RouteProp<MyJobsStackParamList, 'ClientJobDetail'>>();
  // Seeded from the hub card, then re-read canonically on every focus so an
  // edit made in PostJob (title, budget, location, photos, videos) is reflected
  // here the moment the poster comes back, instead of the card's snapshot from
  // whenever the hub last loaded.
  // B14: `version` bumps when the job changes elsewhere (realtime, foreground).
  const { job, missing, refresh: refreshJob, version: jobVersion } = useOwnedJobDetail(params.job);

  const { user } = useAuth();
  // n7 — `summaries` is the shared hook's ONE profile_review_summaries() call
  // over the offers' worker ids (worker role, REVEALED reviews only); null
  // until it answers. The ranking and every card's rating read it, never the
  // profile's legacy mixed aggregate.
  const {
    offers: bids,
    loading,
    error,
    refresh: refreshBids,
    summaries,
  } = useJobOffers(job.id, { summaries: true });
  // The stated deterministic default order (lib/compareBids.ts — the single ordering source) leads
  // with rating, so "Highest Rated" is the default made explicit: the row shows the list's real order.
  const [sort, setSort] = useState<BidSortChip>('rating');
  const [refreshing, setRefreshing] = useState(false);
  const [acceptingId, setAcceptingId] = useState<string | null>(null);
  const [pendingAccept, setPendingAccept] = useState<OfferWithWorker | null>(null);
  // P3 (owner, 2026-11-16): bids are read, compared and decided on this page. Which bid is open in
  // place (undefined = the top bid by the current sort); the bid waiting on the decline pop-up; the
  // decline in flight; the bid being countered in the sheet (null = closed).
  const [openBidId, setOpenBidId] = useState<string | null | undefined>(undefined);
  const [pendingDecline, setPendingDecline] = useState<OfferWithWorker | null>(null);
  const [declining, setDeclining] = useState(false);
  const [counterSheet, setCounterSheet] = useState<MyJobsStackParamList['Counteroffer'] | null>(null);
  // P12 (owner yes): approve or report in a sheet over this page, the approve screen's own body. Once
  // opened it stays mounted with the page, so a typed report survives a close; it reads on each open.
  const [approveSheet, setApproveSheet] = useState<'unopened' | 'open' | 'closed'>('unopened');
  const openApproveOrDispute = () => setApproveSheet('open');
  const [worker, setWorker] = useState<Profile | null>(null);
  // The job's ledger row. Loaded on focus so returning from Checkout
  // immediately reflects its state truthfully.
  const [payment, setPayment] = useState<Payment | null>(null);
  // Codex R5-A4: an older failed or voided row whose refund failed or was arranged (fetchJobRefundIssue).
  const [refundIssue, setRefundIssue] = useState<Payment | null>(null);
  // The open issue report, if any (phase51) — it freezes release and reroutes
  // the completed-job section to the approval surface.
  const [openDispute, setOpenDispute] = useState<JobDispute | null>(null);
  // A failed payment/dispute read is a different fact from "no payment, no
  // dispute" (F-026): while true, the money and completed-job surfaces below
  // render a retry banner instead of consuming the absent rows as truth.
  const [statusReadError, setStatusReadError] = useState(false);
  const [statusReadAttempt, setStatusReadAttempt] = useState(0);
  // D15: the payments kill switch, read on focus; a failed read is true.
  const [paymentsEnabled, setPaymentsEnabled] = useState(true);
  // Idea 14: whether this job's ledger has been read — a repeat visit's "Confirm $X" push opens
  // Checkout only once it says the visit still waits for its payment.
  const [paymentRead, setPaymentRead] = useState(false);
  // The group 4 review: payments may be paused — the jump to Checkout also waits for that answer.
  const [configRead, setConfigRead] = useState(false);
  // Idea 14: a visit of a repeating job — its line, and "Stop repeating".
  const { series, setSeries } = useJobSeries(job.series_id);
  const [stoppingSeries, setStoppingSeries] = useState(false);
  const [workerError, setWorkerError] = useState<string | null>(null);
  const [rehirable, setRehirable] = useState<Set<string>>(new Set());
  // The exact service address (job_private_details). This is the poster's own
  // screen, so RLS always grants the read; it simply comes back null when the
  // posting never carried one.
  const [privateAddress, setPrivateAddress] = useState<string | null>(null);
  const [addressReadFailed, setAddressReadFailed] = useState(false);
  const [addressReadAttempt, setAddressReadAttempt] = useState(0);
  const [viewerUri, setViewerUri] = useState<string | null>(null);
  const [avatarUri, setAvatarUri] = useState<string | null>(null);
  // Handed to ReviewSection so focusing its comment field can lift the card
  // clear of the keyboard — the review card is the last thing in this list.
  const scrollRef = useRef<ScrollView>(null);

  const acceptingRef = useRef(false);
  const screenMountedRef = useRef(true);
  const currentJobIdRef = useRef(job.id);
  const refreshRunRef = useRef(0);
  const workerRunRef = useRef(0);
  currentJobIdRef.current = job.id;

  const canAccept = job.status === 'open';
  // A4 wiring (A4): once an open job's booked window has ended, accept_offer and every new counter are
  // refused (job_window_over), so its bids stay readable with no accept, counter or decline, and the
  // server's sentence says why. The hourly closer then closes the job.
  const windowOver = canAccept && jobWindowOver({ job, nowMs: serverNowMs() });
  const canDecideBids = canAccept && !windowOver;
  // A retained ClientJobDetail route can be retargeted to another job. Never
  // render the previous assignment while this job's profile read is pending.
  const assignedWorker = worker?.id === job.assigned_worker_id ? worker : null;
  const workerName = assignedWorker?.full_name ?? 'the worker';
  // 2026-09-27 (the Lux remake, ruling 10): the settled line addresses the
  // worker by first name so it holds one line on a 393-wide phone.
  const workerFirstName = firstNameOf(assignedWorker?.full_name, 'the worker');
  const accent = categoryAccent(job.category);
  // "An accepted price exists" = the job sits on the hire-to-done track,
  // classified through THE derivation (F-012). Deliberately payment- and
  // dispute-blind — whether the job left the market must not flip on a
  // failed payment read — so it runs payment-null on purpose, instead of
  // reusing `lifecycle` below.
  const hasLifecycle = trackStepIndex(deriveJobLifecycle({ job, payment: null })) >= 0;
  // The rank rows lib/compareBids.ts orders: each pending bid with its
  // worker's summary mapped to CompareWorker (null while unanswered → unrated
  // → last as a block) and the offer itself for the card.
  const pendingBids = useMemo(
    () =>
      bids.filter((bid) => bid.status === 'pending').map((bid) => ({
        id: bid.id,
        amount_cents: bid.amount_cents,
        created_at: bid.created_at,
        worker: compareWorkerFromSummary(summaries?.get(bid.worker_id)),
        offer: bid,
      })),
    [bids, summaries]
  );
  // `job.bid_count` includes withdrawn/rejected history. Only pending rows can
  // drive the poster's actionable status, even while the fresh read loads.
  const visibleBidCount = pendingBids.length;
  const displayedAmountCents = hasLifecycle
    ? job.final_amount_cents ?? job.budget_cents
    : job.budget_cents;
  const completionPhotos = completionPhotosOf(job);
  const completionVideos = completionVideosOf(job);
  const hasCompletionEvidence = completionPhotos.length > 0 || completionVideos.length > 0;
  // Fix run D11: the section names what it actually holds — "Before & after"
  // only when there IS a before (the poster's own media) and an after.
  const hasBefore = job.photos.length + job.videos.length > 0;
  const evidenceTitle = hasCompletionEvidence
    ? hasBefore
      ? 'Before & After'
      : 'Finished Work'
    : 'Your Original Media';
  // Always the poster's own view of their job, so isPoster is unconditionally
  // true here — this is the one screen that legitimately shows "In Progress".
  const actionableBidCount = loading && bids.length === 0 ? null : visibleBidCount;
  const stage = jobStage(job.status, actionableBidCount, true);
  // THE lifecycle derivation point (run addendum §1) — the completed-job fork
  // below branches on this, never on a hand-rolled status+payment combo.
  const lifecycle = deriveJobLifecycle({
    job,
    payment,
    // A failed read derives 'unknown', never "no dispute" (F-026).
    hasOpenDispute: statusReadError ? 'unknown' : !!openDispute,
  });
  // THE funding-CTA derivation (AUD-P1-02) — expressed once in lib/payments,
  // never as a per-branch status conditional. The worker starting or even
  // finishing must never strand an unfunded job with no checkout path.
  const canFundNow = canOfferJobFunding({
    viewerId: user?.id,
    job,
    payment,
    hasOpenDispute: !!openDispute,
    nowMs: serverNowMs(),
  });
  // A4 wiring (A5, G1b-2): whether this customer already reviewed the job, read on each focus while
  // it is completed (the hub's own read, fetchMyReviewedJobIds), so a return from the review sees it.
  // Kept per job; null = not read yet. A failed read keeps what was known (a review is never taken
  // back), and with nothing known the page offers the review as before.
  const [reviewRead, setReviewRead] = useState<{ jobId: string; reviewed: boolean } | null>(null);
  const reviewedByMe = reviewRead?.jobId === job.id ? reviewRead.reviewed : null;
  const reviewReadWanted = !!user && lifecycle === 'completed';
  useFocusEffect(
    useCallback(() => {
      if (!reviewReadWanted || !user) return;
      let active = true;
      const readJobId = job.id;
      fetchMyReviewedJobIds(user.id, [readJobId]).then(
        ({ data, error }) => {
          if (!active || error) return;
          setReviewRead({ jobId: readJobId, reviewed: data.has(readJobId) });
        },
        () => undefined
      );
      return () => {
        active = false;
      };
    }, [reviewReadWanted, user, job.id])
  );
  // Idea 14: from a repeat visit's "Confirm $X" push — Checkout, once, and only when this visit can
  // still be funded (a visit already paid, or a closed funding window, stays here).
  const checkoutIntentRef = useRef(false);
  useEffect(() => {
    if ((params.intent !== 'checkout' && params.intent !== 'pay') || checkoutIntentRef.current || !paymentRead || !configRead) return;
    checkoutIntentRef.current = true;
    if (canFundNow && paymentsEnabled) navigation.navigate('Checkout', { job, oneTap: params.intent === 'pay' });
  }, [params.intent, paymentRead, configRead, canFundNow, paymentsEnabled, job, navigation]);

  // 2026-09-30 (idea 20): the card saved for one-tap hiring, read while there is a bid to accept
  // (card path only). The accept's confirm names it, and only a confirm that named it pays at once.
  const [savedCard, setSavedCard] = useState<SavedCard | null>(null);
  const [cardsRead, setCardsRead] = useState(paymentsMode !== 'stripe');
  const oneTapCardRef = useRef<string | null>(null);
  useFocusEffect(
    useCallback(() => {
      let active = true;
      if (paymentsMode !== 'stripe' || !canAccept) return;
      listSavedCards().then(({ data }) => {
        if (!active) return;
        setSavedCard(data[0] ?? null);
        setCardsRead(true);
      });
      return () => {
        active = false;
      };
    }, [canAccept])
  );

  // Idea 20: a bid push's Accept & pay — that offer's own confirm opens once the bids and the saved
  // card are read ("Accept & pay $X", naming the card: money and hiring keep their confirm). Once per
  // visit; an offer no longer open simply leaves the screen as it is.
  const acceptIntentRef = useRef(false);
  useEffect(() => {
    if (params.intent !== 'accept' || !params.offerId || acceptIntentRef.current || loading || !canDecideBids || !cardsRead) return;
    acceptIntentRef.current = true;
    // Only a bid still open: a countered or withdrawn one leaves the screen as it is.
    const pending = pendingBids.find((bid) => bid.id === params.offerId);
    if (pending) confirmAccept(pending.offer);
    // confirmAccept is this render's own; the gate above is what the effect waits on.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [params.intent, params.offerId, loading, canDecideBids, cardsRead, pendingBids]);

  // A1 — cancel_job('customer_cancelled'), the one cancel path. The ref is the double-tap guard;
  // the state only draws the spinner. Payment and fee terms are read fresh at the tap, so the
  // confirm names the money as it stands now (the server decides again when the call lands).
  const cancellingRef = useRef(false);
  const [cancelling, setCancelling] = useState(false);
  async function handleCancelJob() {
    if (cancellingRef.current) return;
    cancellingRef.current = true;
    setCancelling(true);
    const cancelledJobId = job.id;
    try {
      let preview: ReturnType<typeof customerCancelPreview> = null;
      if (job.status === 'open') {
        preview = { kind: 'no_charge' };
      } else {
        const [paymentResult, termsResult] = await Promise.all([
          fetchJobPaymentState(cancelledJobId),
          fetchCancelTerms(cancelledJobId),
        ]);
        if (!paymentResult.error && !termsResult.error) {
          preview = customerCancelPreview({ job, payment: paymentResult.data, terms: termsResult.data, nowMs: serverNowMs() });
        }
      }
      if (!screenMountedRef.current || currentJobIdRef.current !== cancelledJobId) return;
      const ok = await confirmAsync({
        ...customerCancelConfirm(preview, { workerFirstName, format: formatBudget }),
        destructive: true,
      });
      if (!ok) return;
      // S6: the fee this confirm showed is the most the server may take (cancel_job_within_fee).
      const { error: cancelError } = await cancelJobWithinFee(cancelledJobId, cancelFeeLimitCents(preview));
      // F13: an own mutation — the cached hub and feed are out of date.
      invalidateJobs();
      if (!screenMountedRef.current || currentJobIdRef.current !== cancelledJobId) return;
      if (cancelError) {
        await alertAsync('Could not cancel the job', userMessage(cancelError));
      }
      // Success or not, re-read: the job page then shows what actually happened to the job and the money.
      setStatusReadAttempt((attempt) => attempt + 1);
      await refreshJob();
    } finally {
      cancellingRef.current = false;
      if (screenMountedRef.current) setCancelling(false);
    }
  }

  async function handleStopSeries() {
    if (!series || stoppingSeries) return;
    const ok = await confirmAsync({
      title: 'Stop repeating?',
      message: 'Visits already booked stay booked. No new visits will be offered or posted.',
      confirmText: 'Stop Repeating',
      destructive: true,
    });
    if (!ok) return;
    setStoppingSeries(true);
    const { data, error: stopError } = await stopJobSeries(series.id);
    // F13: an own mutation — the cached hub and feed are out of date.
    invalidateJobs();
    if (!screenMountedRef.current) return;
    setStoppingSeries(false);
    if (stopError) {
      await alertAsync('Could not stop the repeat', userMessage(stopError));
      return;
    }
    if (data) setSeries(data);
  }

  // D14: an unfunded stripe row's funding window. Open → the countdown rides
  // the funding card; closed → canFundNow already refuses (D9), and the card
  // below says so and offers a re-read, never a charge into a lapsed row.
  const fundingDueMs =
    payment?.status === 'unfunded' && payment.funding_due_at
      ? Date.parse(payment.funding_due_at)
      : null;
  const fundingWindowOpen =
    fundingDueMs != null && Number.isFinite(fundingDueMs) && serverNowMs() < fundingDueMs;
  const fundingWindowClosed =
    fundingDueMs != null && Number.isFinite(fundingDueMs) && serverNowMs() >= fundingDueMs;
  // D23: approved, payout pending — the completed branch offers Review for it.
  const releaseRequested = !!payment && isReleaseRequested(payment);
  const stripe = paymentsMode === 'stripe';

  useEffect(() => {
    screenMountedRef.current = true;
    return () => {
      screenMountedRef.current = false;
      refreshRunRef.current += 1;
    };
  }, []);

  const loadAssignedWorker = useCallback(async () => {
    const workerId = job.assigned_worker_id;
    const jobId = job.id;
    const runId = ++workerRunRef.current;
    if (canAccept || !workerId) {
      setWorker(null);
      setWorkerError(null);
      return;
    }

    setWorkerError(null);
    const result = await fetchProfileById(workerId);
    if (
      runId !== workerRunRef.current ||
      currentJobIdRef.current !== jobId ||
      !screenMountedRef.current
    ) {
      return;
    }
    if (result.error) setWorkerError(userMessage(result.error));
    else setWorker(result.data);
  }, [canAccept, job.assigned_worker_id, job.id]);

  useEffect(() => {
    // React Navigation can retarget this retained route to another job. Modal,
    // viewer, sort, and payment state belong to the old job and must not follow.
    refreshRunRef.current += 1;
    setSort('rating');
    setRefreshing(false);
    setPendingAccept(null);
    setViewerUri(null);
    setAvatarUri(null);
    setWorkerError(null);
    setPayment(null);
    setRefundIssue(null);
    setOpenDispute(null);
    setStatusReadError(false);
    setPaymentRead(false);
  }, [job.id]);

  // The ledger row, re-read on every focus: Checkout and the approval flow are
  // one push away and the money label here must follow what actually happened
  // there. job_payment_state() (phase51) also runs the 72h auto-release check
  // on the way — the on-read pattern; there is no cron.
  useFocusEffect(
    useCallback(() => {
      let active = true;
      // A11 (2026-10-03): a cancelled job keeps its money record — a ban queues the refund
      // (20261003000100) and cancel_job() directs it — so the read runs there too and the
      // card below shows what happened to the payment. Only an open post has nothing to read.
      if (job.status === 'open') return;
      Promise.all([fetchJobPaymentState(job.id), fetchOpenJobDispute(job.id), fetchJobRefundIssue(job.id)]).then(
        ([paymentResult, disputeResult, issueResult]) => {
          if (!active) return;
          if (!paymentResult.error) setPayment(paymentResult.data);
          if (!disputeResult.error) setOpenDispute(disputeResult.data);
          if (!issueResult.error) setRefundIssue(issueResult.data);
          // Idea 14: the checkout intent waits for a ledger actually read.
          if (!paymentResult.error && !disputeResult.error && !issueResult.error) setPaymentRead(true);
          // Any read failing marks them all failed: they feed the same
          // lifecycle answer, and a retry re-runs them together.
          setStatusReadError(!!(paymentResult.error || disputeResult.error || issueResult.error));
        }
      );
      return () => {
        active = false;
      };
    }, [job.id, job.status, statusReadAttempt, jobVersion])
  );

  // B14: approved and on its way — re-read every 30 s while this screen is on
  // top, so the card moves to released without leaving.
  useFocusedPoll(!!payment && isReleaseRequested(payment) && !isReleased(payment), () =>
    setStatusReadAttempt((attempt) => attempt + 1)
  );

  useFocusEffect(
    useCallback(() => {
      let active = true;
      fetchRemoteConfig().then((config) => {
        if (!active) return;
        setPaymentsEnabled(config.paymentsEnabled);
        setConfigRead(true);
      });
      return () => {
        active = false;
      };
    }, [])
  );

  useEffect(() => {
    setWorker(null);
    void loadAssignedWorker();
    return () => {
      workerRunRef.current += 1;
    };
  }, [loadAssignedWorker]);
  useEffect(() => {
    let active = true;
    setPrivateAddress(null);
    setAddressReadFailed(false);
    fetchJobLocation(job.id).then(({ data, error }) => {
      if (!active) return;
      // A failed read is not "this posting carries no address" — the timing
      // card says so and offers a retry instead of omitting the row (F-026).
      if (error) setAddressReadFailed(true);
      else setPrivateAddress(data?.address_line ?? null);
    });
    return () => {
      active = false;
    };
  }, [job.id, addressReadAttempt]);

  // "Hire Again" is client-scoped by definition: only workers who have already
  // completed a job for *this* client. Workers never see this in reverse.
  useEffect(() => {
    if (!user) return;
    let active = true;
    fetchRehirableWorkerIds(user.id).then(({ data }) => {
      if (active) setRehirable(data);
    });
    return () => {
      active = false;
    };
  }, [user]);

  const sortedBids = useMemo(() => sortBidsForChip(pendingBids, sort), [pendingBids, sort]);
  // Look order 1.4: the first bids cascade in, once (hooks/useEntrance.ts useEntered).
  const bidsEntered = useEntered(sortedBids.length > 0);

  // 2026-09-26 (the refresh, audit M-5): the fee is shown BEFORE the accept,
  // from the same quote_job_price() the worker's composer and Checkout use —
  // one total per distinct pending amount, never a rate computed here.
  const [quotes, setQuotes] = useState<Record<number, JobPriceQuote>>({});
  const pendingAmountsKey = pendingBids.map((b) => b.amount_cents).join(',');
  useEffect(() => {
    let active = true;
    const amounts = Array.from(new Set(pendingBids.map((b) => b.amount_cents)));
    Promise.all(amounts.map((cents) => quoteJobPrice(cents).then((r) => [cents, r.data] as const))).then(
      (rows) => {
        if (!active) return;
        const next: Record<number, JobPriceQuote> = {};
        for (const [cents, quote] of rows) if (quote) next[cents] = quote;
        setQuotes(next);
      }
    );
    return () => {
      active = false;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [pendingAmountsKey]);
  const acceptQuote = pendingAccept ? quotes[pendingAccept.amount_cents] ?? null : null;

  // 2026-09-26 (the refresh, audit M-1 / M-4): THE ONE DECISION this page exists
  // for, pinned in a bar under the scroll instead of at the end of it — derived
  // from the same lifecycle the hub's next-action line reads, so the sentence on
  // the hub card and the button here always agree. Null = nothing to decide.
  // Codex R11-A2: no release time once a refund of the payment failed (the button's shorter label).
  // A4 wiring (P1): the server's release time (release_due_at), shown only while it is ahead: the
  // timer runs every 10 minutes, so a passed time is no promise and is not shown.
  const approvalDeadline = isRefundFailureRecorded(payment) ? null : releaseDeadlineMs(job);
  const primaryAction: { label: string; onPress: () => void } | null = (() => {
    if (statusReadError) return null;
    // P3: no bar while bids are open: each bid opens in place with its own Accept.
    if (canAccept) return null;
    // The funding CTA renders from canOfferJobFunding ALONE (AUD-P1-02), and
    // D15's kill switch hides it in every mode.
    const fundingAction = canFundNow ? (paymentsEnabled ? { label: 'Protect Payment in Checkout', onPress: () => navigation.navigate('Checkout', { job }) } : null) : undefined;
    if (fundingAction !== undefined) return fundingAction;
    switch (lifecycle) {
      case 'awaiting_approval':
        // A4 wiring (A5, G1b-3): the float names no time, so it stays one line on every phone; the
        // approval card below says the server's time, once, while it is ahead.
        return { label: 'Review & Approve the Work', onPress: openApproveOrDispute };
      case 'disputed':
        return openDispute
          ? { label: 'Manage Your Report', onPress: openApproveOrDispute }
          : null;
      case 'completed':
        // A4 wiring (A5, G1b-2): a review already left is not offered again; the same page shows it
        // (and its tip card).
        // A2 (P8-18): a payment refunded after a report still leaves the review open (create_review allows it).
        return payment && (isReleased(payment) || releaseRequested || payment.status === 'refunded' || payment.status === 'partially_refunded')
          ? {
              label: reviewedByMe === true ? 'See Your Review' : stripe || !isReleased(payment) ? 'Leave a Review' : 'Review & Tip',
              onPress: () => navigation.navigate('ReviewAndTip', { job }),
            }
          : null;
      default:
        return null;
    }
  })();
  // The status line under the title: the My Jobs row's own next-step sentence (the one derivation,
  // myJobsNextAction), so the row and this page say the same thing. Open jobs keep the bid count
  // in the hero's foot; a cancelled job says it in its own card. No release time here: the approval
  // card carries it, so it is said once. A4 wiring (A5): a review already left reads "Closed"
  // (G1b-2), and the payments pause is passed so a waiting hire is not told to check out (G1b-4).
  const nextStepLine =
    canAccept || lifecycle === 'unknown' || lifecycle === 'cancelled'
      ? null
      : myJobsNextAction({
          perspective: 'customer',
          state: lifecycle,
          releaseDeadline: null,
          reviewedByMe: reviewedByMe === true,
          checkoutOpen: paymentsEnabled,
        });

  async function onRefresh() {
    const runId = ++refreshRunRef.current;
    const refreshJobId = job.id;
    setRefreshing(true);
    try {
      const [jobResult] = await Promise.all([
        refreshJob(),
        canAccept ? refreshBids() : Promise.resolve(),
        !canAccept && job.assigned_worker_id ? loadAssignedWorker() : Promise.resolve(),
      ]);
      if (
        runId === refreshRunRef.current &&
        currentJobIdRef.current === refreshJobId &&
        screenMountedRef.current &&
        jobResult.error
      ) {
        await alertAsync('Could not refresh job', userMessage(jobResult.error));
      }
    } finally {
      if (runId === refreshRunRef.current && screenMountedRef.current) {
        setRefreshing(false);
      }
    }
  }

  /**
   * Phase 5: an accepted bid flows straight into the protected checkout —
   * hiring and funding are one continuous motion, so instead of the old
   * "success overlay, back to the hub" the screen navigates to Checkout,
   * which re-reads the job canonically and shows the truthful payment state.
   */
  function proceedToCheckout() {
    // Idea 20: when the accept's own confirm named the saved card and the total, Checkout pays with
    // that card at once.
    const card = oneTapCardRef.current;
    navigation.navigate('Checkout', card ? { job, oneTap: true, oneTapCard: card } : { job });
  }

  /**
   * Accepting a bid assigns the job and closes every other bid on it, so it
   * goes through the in-app confirmation rather than firing on one tap. The
   * confirm button disables itself while accept_offer() is in flight, so a
   * second tap cannot send a second accept.
   */
  function confirmAccept(bid: OfferWithWorker) {
    if (!bid.worker || acceptingId || acceptingRef.current) return;
    setPendingAccept(bid);
  }

  async function doAccept(bid: OfferWithWorker) {
    if (!bid.worker || acceptingRef.current) return;
    const acceptedJobId = job.id;
    acceptingRef.current = true;
    setAcceptingId(bid.id);
    const { error } = await acceptOffer(bid.id);
    // F13: an own mutation — the cached hub and feed are out of date.
    invalidateJobs();
    acceptingRef.current = false;
    if (!screenMountedRef.current) return;
    setAcceptingId(null);
    if (currentJobIdRef.current !== acceptedJobId) {
      setPendingAccept(null);
      return;
    }

    if (error) {
      setPendingAccept(null);
      const [jobResult] = await Promise.all([refreshJob(), refreshBids()]);
      if (!screenMountedRef.current || currentJobIdRef.current !== acceptedJobId) return;

      // A network response can be lost after the transaction committed. The
      // canonical job read tells us whether this exact worker was assigned,
      // avoiding a false failure message and a stale open-job screen.
      if (jobResult.data?.assigned_worker_id === bid.worker.id) {
        proceedToCheckout();
        return;
      }
      await alertAsync('Could not confirm bid acceptance', userMessage(error));
      return;
    }

    setPendingAccept(null);
    proceedToCheckout();
  }

  // P3: Bid Detail's decline, on this page: the same declineOffer() and invalidateJobs(), the same
  // failure alert; the bids are read again.
  async function doDecline(bid: OfferWithWorker) {
    if (declining) return;
    setDeclining(true);
    const { error: declineError } = await declineOffer(bid.id);
    // F13: an own mutation — the cached hub and feed are out of date.
    invalidateJobs();
    setDeclining(false);
    setPendingDecline(null);
    if (declineError) {
      await alertAsync('Could not decline this bid', userMessage(declineError));
    }
    void refreshBids();
  }
  // P3: Bid Detail's turn rule and counter count, for one bid on this page.
  function bidTurn(bid: OfferWithWorker) {
    const chain = bids.filter((o) => o.root_offer_id === bid.root_offer_id);
    return {
      canDecide: !!user && isOfferActionableBy(bid, user.id),
      countersLeft: user ? countersRemaining(chain, user.id) : 0,
    };
  }
  const shownOpenBidId =
    openBidId === null || (openBidId !== undefined && sortedBids.some(({ offer }) => offer.id === openBidId))
      ? openBidId
      : sortedBids[0]?.offer.id ?? null;

  if (missing) {
    return (
      <SafeAreaView style={[styles.safe, screenGround(colors, isDark)]} edges={['top']}>
        <ScreenHeader
          title="Job Unavailable"
          onBack={goBackOrHome}
          palette={emeraldColors}
        />
        <View style={styles.missingState}>
          <View style={styles.missingIcon}>
            <Ionicons name="document-text-outline" size={34} color={colors.emerald} />
          </View>
          <Text style={styles.missingTitle}>This job is no longer available</Text>
          <Text style={styles.missingText}>
            It may have been deleted or you may no longer have access to it.
          </Text>
          <Button
            title="Back to My Jobs"
            onPress={() => navigation.popTo('MyJobsHub')}
            palette={emeraldColors}
            style={styles.missingButton}
          />
        </View>
      </SafeAreaView>
    );
  }

  // The failed reads' surface (F-026): every card that renders from the
  // payment/dispute rows is held back behind this retry rather than treating
  // the absent rows as truth. One element, used on the live job and on the
  // cancelled one alike.
  const statusReadBanner = (
    <View style={styles.errorBanner} accessibilityRole="alert">
      <Ionicons name="cloud-offline-outline" size={20} color={colors.danger} />
      <View style={styles.errorCopy}>
        <Text style={styles.errorTitle}>Couldn’t load payment details</Text>
        <Text style={styles.errorMessage}>
          This job’s payment and issue-report info didn’t load, so
          what’s shown may be incomplete. Check your connection and
          retry.
        </Text>
      </View>
      <Button
        title={STATE_COPY.retry}
        size="sm"
        variant="secondary"
        palette={emeraldColors}
        onPress={() => setStatusReadAttempt((attempt) => attempt + 1)}
      />
    </View>
  );

  // Final sweep (2026-10-03): A11 made this screen READ the payment on a
  // cancelled job; this is where it is SHOWN. The ledger's cancellation shape
  // — a held card row directed home (refund_cents set), or the late-cancel
  // fee beside it — reads through the one predicate pair in lib/paymentRules.ts
  // and the glossary's own sentences, never "held in protection" on a job
  // that is over.
  // Codex R5-A4: with no active row, a cancelled job shows the voided row whose refund failed or
  // was arranged (a late charge refunded in full), so the customer is never told nothing happened.
  const cancelledPayment = payment ?? refundIssue;
  const moneyNoteFor = (row: Payment | null) => {
    if (!row) return null;
    // Pack 1, F2: the refund failed at the provider: never "goes back to your card".
    if (isRefundFailed(row)) {
      // G1-2: only a queued refund is "the refund of the rest" (a partly refunded fee row's rest landed).
      return isRefundQueued(row) && isCancellationFeeKept(row)
        ? `The cancellation fee goes to ${workerFirstName}. The refund of the rest to your card didn’t go through; Brazos will arrange it another way.`
        : 'The refund to your card didn’t go through. Brazos will arrange it another way.';
    }
    // P3: the owner made that refund another way; never "went back to your card".
    if (isRefundArranged(row)) {
      return 'The refund to your card didn’t go through, so Brazos refunded you another way.';
    }
    if (isCancellationFeeKept(row)) {
      return `The cancellation fee goes to ${workerFirstName}; the rest goes back to your card — usually within 5–10 business days.`;
    }
    if (isRefundQueued(row)) {
      return 'It goes back to your card — usually within 5–10 business days.';
    }
    if (row.status === 'refunded' || row.status === 'partially_refunded') {
      return 'It went back to your card.';
    }
    return null;
  };
  const cancelledMoneyNote = moneyNoteFor(cancelledPayment);

  // The hero's bid count: shown as it changes, and spoken on iOS (E4) where the live region is not.
  const bidCountLine =
    loading && bids.length === 0
      ? 'Checking bids…'
      : error && bids.length === 0
        ? 'Bids unavailable'
        : formatPendingBidCount(visibleBidCount);

  return (
    <SafeAreaView style={[styles.safe, screenGround(colors, isDark)]} edges={['top']}>
      <ScreenHeader
        title="Job Details"
        onBack={goBackOrHome}
        palette={emeraldColors}
      />

      <KeyboardAvoid
        style={styles.flex}
        behavior={Platform.OS === 'ios' ? 'padding' : undefined}
      >
        <ScrollView
          ref={scrollRef}
          contentContainerStyle={[
            styles.content,
            { paddingHorizontal: contentPaddingX, gap: contentGap },
            primaryAction ? { paddingBottom: contentGap } : { paddingBottom: navClearance },
          ]}
          keyboardShouldPersistTaps="handled"
          // Swiping the list down puts the keyboard away, so it never has to
          // be dismissed by hunting for empty space to tap.
          keyboardDismissMode="on-drag"
          showsVerticalScrollIndicator={false}
          refreshControl={
            <RefreshControl
              refreshing={refreshing}
              onRefresh={onRefresh}
              tintColor={colors.emerald}
              colors={[colors.emerald]}
            />
          }
        >
        <View
          style={[
            styles.jobHero,
            { padding: jobHeroPadding, borderRadius: jobHeroRadius },
            isDark && styles.jobHeroDark,
            !canAccept && styles.jobHeroActive,
            // 2026-09-29 (LUX-LIST-2 #6): the lit card in both schemes, as the approved reference
            // (.shots/refresh/depth/ "S", job-assigned) drew this hero — its own fill, rim and lift.
            litCardStyle(isDark),
          ]}
        >
          <View style={styles.heroTopRow}>
            <StatusBadge
              status={stage.statusKey}
              label={
                hasLifecycle && !statusReadError && lifecycle !== 'unknown'
                  ? jobPillLabel(lifecycle, payment?.status) ?? stage.label
                  : stage.label
              }
            />
            <Text style={[styles.postedAt, !canAccept && styles.heroTextLight]}>
              Posted {formatTimeAgo(job.created_at)}
            </Text>
          </View>

          <Text style={[styles.jobTitle, !canAccept && styles.heroTitleLight]}>
            {job.title}
          </Text>
          {nextStepLine ? (
            <Text style={styles.nextStep} numberOfLines={2}>
              {nextStepLine}
            </Text>
          ) : null}

          <View style={styles.jobMetaRow}>
            {/* Master 8: a sage squircle behind a gold hairline, with the
                category glyph in gold; light keeps the category accents. */}
            <View
              style={[
                styles.iconCircle,
                { width: iconCircleSize, height: iconCircleSize },
                // LUX-LIST-2 #6: the lit tile in dark; light keeps the category colour.
                isDark ? [styles.iconCircleDark, litCardStyle(true, 'tile')] : { backgroundColor: accent.bg },
              ]}
            >
              <CategoryGlyph
                name={JOB_CATEGORY_ICONS[job.category] ?? 'ellipsis-horizontal'}
                size={18}
                color={isDark ? colors.emerald : accent.icon}
                filled={!isDark}
                bare
              />
            </View>
            <Text
              style={[styles.jobMeta, !canAccept && styles.heroTextLight]}
              numberOfLines={2}
            >
              {JOB_CATEGORY_LABELS[job.category] ?? job.category}
              {job.location ? ` · ${job.location}` : ''}
            </Text>
          </View>

          <View style={[styles.jobFooter, isDark && styles.dividerDark]}>
            <View>
              <Text
                style={[
                  styles.valueLabel,
                  !canAccept && styles.heroEyebrowLight,
                  isDark && styles.valueLabelDark,
                ]}
              >
                {hasLifecycle ? 'AGREED PRICE' : 'BUDGET'}
              </Text>
              <Text style={[styles.budget, !canAccept && styles.heroTitleLight]}>
                {hasLifecycle
                  ? formatBudget(displayedAmountCents)
                  : hasBudget(job)
                    ? budgetRangeLabel(job)
                    : formatBudget(null)}
              </Text>
            </View>
            {canAccept ? (
              <>
                <Text style={styles.bidCount} accessibilityLiveRegion="polite">
                  {bidCountLine}
                </Text>
                <Announce message={bidCountLine} />
              </>
            ) : null}
          </View>

          <JobOwnerActions
            jobId={job.id}
            posterId={job.client_id}
            status={job.status}
            style={[styles.ownerActions, isDark && styles.dividerDark]}
          />
        </View>

        <Card palette={emeraldColors} style={[styles.scopeCard, isDark && styles.hairlineDark]}>
          <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>JOB SCOPE</Text>
          <Text style={styles.scopeDescription} selectable>
            {job.description}
          </Text>
          <View style={[styles.scopeTag, isDark && styles.scopeTagDark]}>
            <CategoryGlyph
              name={JOB_CATEGORY_ICONS[job.category] ?? 'ellipsis-horizontal'}
              size={15}
              color={colors.emerald}
              filled={!isDark}
              bare
            />
            <Text style={styles.scopeTagText}>
              {JOB_CATEGORY_LABELS[job.category] ?? job.category}
            </Text>
          </View>
        </Card>

        {arrivalWindowLabel(job) || privateAddress || addressReadFailed || series ? (
          <Card palette={emeraldColors} style={[styles.timingCard, isDark && styles.hairlineDark]}>
            <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>TIMING &amp; ADDRESS</Text>
            {arrivalWindowLabel(job) ? (
              <View style={styles.timingRow}>
                {/* Master 16 sets both logistics glyphs in a gold ring. */}
                <View style={[styles.timingGlyph, isDark && styles.timingGlyphDark]}>
                  <Ionicons
                    name="time-outline"
                    size={17}
                    color={colors.emerald}
                  />
                </View>
                <Text style={styles.timingText}>{arrivalWindowLabel(job)}</Text>
              </View>
            ) : null}
            {privateAddress ? (
              <View style={styles.timingRow}>
                <View style={[styles.timingGlyph, isDark && styles.timingGlyphDark]}>
                  <Ionicons
                    name="lock-closed-outline"
                    size={17}
                    color={colors.emerald}
                  />
                </View>
                <View style={styles.timingCopy}>
                  <Text style={styles.timingText} selectable>
                    {privateAddress}
                  </Text>
                  <Text style={styles.timingCaption}>
                    Private — only you and the worker you hire can see this address.
                  </Text>
                </View>
              </View>
            ) : addressReadFailed ? (
              // A failed read, surfaced as itself — never rendered as "this
              // posting has no exact address" (F-026).
              <View style={styles.errorBanner} accessibilityRole="alert">
                <Ionicons name="cloud-offline-outline" size={20} color={colors.danger} />
                <View style={styles.errorCopy}>
                  <Text style={styles.errorTitle}>Couldn’t load the exact address</Text>
                  <Text style={styles.errorMessage}>
                    Check your connection and retry.
                  </Text>
                </View>
                <Button
                  title={STATE_COPY.retry}
                  size="sm"
                  variant="secondary"
                  palette={emeraldColors}
                  onPress={() => setAddressReadAttempt((attempt) => attempt + 1)}
                />
              </View>
            ) : null}
            {/* Idea 14: a visit of a repeating job says so, with the one thing to do about it. */}
            {series ? (
              <RepeatNote series={series} perspective="customer" busy={stoppingSeries} onEnd={() => void handleStopSeries()} />
            ) : null}
          </Card>
        ) : null}

        {canAccept && (job.photos.length > 0 || job.videos.length > 0) ? (
          <Card palette={emeraldColors} style={[styles.mediaCard, isDark && styles.hairlineDark]}>
            <Text accessibilityRole="header" style={styles.sectionTitle}>Posting Media</Text>
            <Text style={styles.sectionCaption}>What workers can review before bidding.</Text>
            {job.photos.length > 0 ? (
              <ScrollView
                horizontal
                showsHorizontalScrollIndicator={false}
                contentContainerStyle={styles.photoRow}
              >
                {job.photos.map((url) => (
                  <Pressable
                    key={url}
                    onPress={() => setViewerUri(url)}
                    accessibilityRole="button"
                    accessibilityLabel="Open posting photo"
                  >
                    <RemoteImage uri={url} style={styles.beforeAfterPhoto} />
                  </Pressable>
                ))}
              </ScrollView>
            ) : null}
            {job.videos.length > 0 ? (
              <ScrollView
                horizontal
                showsHorizontalScrollIndicator={false}
                contentContainerStyle={styles.photoRow}
              >
                {job.videos.map((url) => (
                  <JobVideo key={url} uri={url} label="Job video" />
                ))}
              </ScrollView>
            ) : null}
          </Card>
        ) : null}

        {canAccept && error && bids.length > 0 ? (
          <View style={styles.errorBanner}>
            <Ionicons name="cloud-offline-outline" size={20} color={colors.danger} />
            <View style={styles.errorCopy}>
              <Text style={styles.errorTitle}>Bids may be out of date</Text>
              <Text style={styles.errorMessage} selectable>
                {error}
              </Text>
            </View>
            <Pressable
              onPress={onRefresh}
              disabled={refreshing}
              hitSlop={touchSlop(textLine(styles.retryText))}
              accessibilityRole="button"
              accessibilityLabel="Retry loading bids"
            >
              <Text style={styles.retryText}>{refreshing ? 'Trying…' : STATE_COPY.retry}</Text>
            </Pressable>
          </View>
        ) : null}

        {windowOver ? (
          // A4 wiring (A4): the screen's own notice card, with accept_offer's sentence for the customer.
          <Card palette={emeraldColors} style={[styles.noticeCard, styles.noticeStack, isDark && styles.hairlineDark]}>
            <View style={styles.noticeRow}>
              <Ionicons name="time-outline" size={20} color={colors.textMuted} />
              <Text style={styles.noticeText}>{BOOKED_TIME_PASSED.customerAccept}</Text>
            </View>
            <Button
              title="Post Again"
              variant="secondary"
              onPress={() => navigateAcrossTabs('Home', 'PostJob', { reuseJobId: job.id })}
            />
          </Card>
        ) : null}

        {canAccept ? (
          loading ? (
            <View style={styles.loadingState}>
              <ActivityIndicator size="large" color={colors.emerald} />
              <Text style={styles.loadingText}>Loading bids…</Text>
            </View>
          ) : error && bids.length === 0 ? (
            <View style={styles.empty}>
              <View style={[styles.emptyIcon, isDark && styles.emptyIconDark]}>
                <Ionicons name="cloud-offline-outline" size={32} color={colors.emerald} />
              </View>
              <Text style={styles.emptyTitle}>Couldn’t load bids</Text>
              <Text style={styles.emptyText} selectable>
                {error}
              </Text>
              <Button
                title="Try Again"
                onPress={onRefresh}
                loading={refreshing}
                palette={emeraldColors}
                style={styles.retryButton}
              />
            </View>
          ) : pendingBids.length === 0 ? (
            <View style={styles.empty}>
              <View style={[styles.emptyIcon, isDark && styles.emptyIconDark]}>
                <Ionicons name="people-outline" size={32} color={colors.emerald} />
              </View>
              <Text style={styles.emptyTitle}>
                {bids.length > 0 ? 'No active bids' : 'No bids yet'}
              </Text>
              <Text style={styles.emptyText}>
                {bids.length > 0
                  ? 'Previous bids were withdrawn or closed. New pending bids will appear here.'
                  : 'When workers bid on this job, they’ll appear here.'}
              </Text>
            </View>
          ) : (
            <>
              <View style={styles.bidSectionHeader}>
                <View>
                  <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>BIDS</Text>
                  <Text style={styles.bidSectionTitle}>
                    {pendingBids.length}{' '}
                    {pendingBids.length === 1 ? 'bid' : 'bids'} to compare
                  </Text>
                </View>

              </View>
              {pendingBids.length > 1 && (
                <SegmentedControl
                  options={BID_SORT_CHIPS}
                  value={sort}
                  onChange={setSort}
                  palette={emeraldColors}
                />
              )}

              <View style={styles.bidList}>
                {sortedBids.map(({ offer: bid }, index) => {
                  // A const narrows ONCE and survives into the closures — the
                  // five `bid.worker!` assertions this replaces were sound
                  // only by inspection (hardening A8).
                  const worker = bid.worker;
                  const avatarUrl = worker?.avatar_url ?? null;
                  return (
                    <EntranceView key={bid.id} index={entranceSlot(index)} skip={bidsEntered}>
                      <OfferCard
                        variant="list"
                        offer={bid}
                        summary={summaries?.get(bid.worker_id) ?? null}
                        allInCents={quotes[bid.amount_cents]?.total_cents ?? null}
                        palette={emeraldColors}
                        canAccept={canDecideBids}
                        accepting={acceptingId === bid.id}
                        disabled={acceptingId !== null && acceptingId !== bid.id}
                        onAccept={() => confirmAccept(bid)}
                        onOpenDetail={() =>
                          navigation.navigate('BidDetail', { job, offerId: bid.id })
                        }
                        onViewProfile={
                          worker
                            ? () =>
                                navigation.navigate('WorkerProfile', {
                                  workerId: worker.id,
                                  workerName: worker.full_name ?? undefined,
                                })
                            : undefined
                        }
                        onLongPressAvatar={
                          avatarUrl ? () => setAvatarUri(avatarUrl) : undefined
                        }
                        canRehire={!!worker && rehirable.has(worker.id)}
                        onHireAgain={
                          worker
                            ? () =>
                                navigation.navigate('PostJob', {
                                  hireWorkerId: worker.id,
                                  hireWorkerName: worker.full_name ?? 'this worker',
                                })
                            : undefined
                        }
                        inPlace={{
                          open: shownOpenBidId === bid.id,
                          onToggle: () => setOpenBidId(shownOpenBidId === bid.id ? null : bid.id),
                          ...bidTurn(bid),
                          onDecline: () => setPendingDecline(bid),
                          onCounter: () =>
                            setCounterSheet({
                              job,
                              offer: bid,
                              counterpartyName: worker?.full_name ?? 'this worker',
                              countersRemaining: bidTurn(bid).countersLeft,
                            }),
                          // A2-M5 A9: past the booked time the card makes no "Open until" promise.
                          windowOver,
                        }}
                      />
                    </EntranceView>
                  );
                })}
              </View>
            </>
          )
        ) : (
          <>
            {job.status === 'cancelled' ? (
              <>
                <Card palette={emeraldColors} style={[styles.cancelledCard, isDark && styles.hairlineDark]}>
                  <View style={styles.cancelledIcon}>
                    <Ionicons name="close" size={22} color={colors.neutral} />
                  </View>
                  <View style={styles.errorCopy}>
                    <Text style={styles.cancelledTitle}>This job was cancelled</Text>
                    <Text style={styles.cancelledText}>
                      {payment
                        ? 'The job remains here for your records; what happened to the payment is below.'
                        : refundIssue
                          ? 'The job remains here for your records.'
                          : 'No further action is needed. The job remains here for your records.'}
                    </Text>
                  </View>
                </Card>
                {/* The money on a cancelled job (A11, final sweep): the refund the
                    ban or the cancellation queued, in the glossary's own words. */}
                {statusReadError ? (
                  statusReadBanner
                ) : cancelledPayment ? (
                  <Card palette={emeraldColors} style={[styles.paymentCard, isDark && styles.hairlineDark]}>
                    <View style={[styles.paymentShield, isDark && styles.paymentShieldDark]}>
                      <Ionicons name="shield-outline" size={22} color={isDark ? colors.emerald : colors.mark} />
                    </View>
                    <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>
                      {paymentEyebrow()}
                    </Text>
                    <MoneyText
                      cents={customerChargeCents(cancelledPayment)}
                      state={cancelledPayment.status}
                      refundQueued={isRefundQueued(cancelledPayment)}
                      feeKept={isCancellationFeeKept(cancelledPayment)}
                      refundFailed={isRefundFailed(cancelledPayment)}
                      refundArranged={isRefundArranged(cancelledPayment)}
                      counterpartFirstName={workerFirstName}
                    />
                    {cancelledMoneyNote ? <Text style={styles.paymentNote}>{cancelledMoneyNote}</Text> : null}
                    {/* R5-A4: beside an active row, the older row's failed or arranged refund too. */}
                    {payment && refundIssue ? <Text style={styles.paymentNote}>{moneyNoteFor(refundIssue)}</Text> : null}
                  </Card>
                ) : null}
              </>
            ) : (
              <>
            {hasLifecycle ? (
              <Card palette={emeraldColors} style={[styles.progressCard, isDark && styles.hairlineDark]}>
                <Text style={[styles.eyebrow, isDark && styles.eyebrowDark, styles.eyebrowGold]}>JOB PROGRESS</Text>
                <Text accessibilityRole="header" style={styles.sectionTitle}>Where Things Stand</Text>
                <JobProgress status={job.status} palette={emeraldColors} />
              </Card>
            ) : null}

            <Card palette={emeraldColors} style={[styles.workerCard, isDark && styles.hairlineDark]}>
              {/* Fix run D11: the worker's name shows ONCE in this card — on
                  the row below, beside the avatar. The card's own title used
                  to repeat it, so the same name sat twice, a line apart. */}
              <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>ASSIGNED WORKER</Text>
              {workerError ? (
                <View style={styles.errorBanner} accessibilityRole="alert">
                  <Ionicons name="cloud-offline-outline" size={20} color={colors.danger} />
                  <View style={styles.errorCopy}>
                    <Text style={styles.errorTitle}>Couldn’t load the worker profile</Text>
                    <Text style={styles.errorMessage} numberOfLines={2}>
                      {workerError}
                    </Text>
                  </View>
                  <Button
                    title={STATE_COPY.retry}
                    size="sm"
                    variant="secondary"
                    palette={emeraldColors}
                    onPress={() => void loadAssignedWorker()}
                  />
                </View>
              ) : null}
              <PressScale
                style={({ pressed }) => [
                  styles.workerRow,
                  // A row inside the worker card is a well, never a second lit card.
                  wellStyle(colors, isDark),
                  pressed && styles.workerRowPressed,
                ]}
                onPress={() =>
                  job.assigned_worker_id &&
                  navigation.navigate('WorkerProfile', {
                    workerId: job.assigned_worker_id,
                    workerName: assignedWorker?.full_name ?? undefined,
                  })
                }
                disabled={!job.assigned_worker_id}
                accessibilityRole={job.assigned_worker_id ? 'button' : undefined}
                accessibilityLabel={
                  job.assigned_worker_id
                    ? `View ${assignedWorker?.full_name ?? 'worker'} profile`
                    : undefined
                }
              >
                <AvatarPressable
                  name={assignedWorker?.full_name}
                  uri={assignedWorker?.avatar_url}
                  size={52}
                  onLongPress={
                    assignedWorker?.avatar_url
                      ? () => setAvatarUri(assignedWorker.avatar_url)
                      : undefined
                  }
                />
                <View style={styles.workerText}>
                  <View style={styles.workerNameRow}>
                    <Text style={styles.workerName} numberOfLines={1}>
                      {assignedWorker?.full_name ?? 'Assigned worker'}
                    </Text>
                  </View>
                  <Text style={styles.workerMeta}>
                    {formatBudget(job.final_amount_cents ?? job.budget_cents)} agreed
                  </Text>
                </View>
                {job.assigned_worker_id && (
                  <Ionicons name="chevron-forward" size={18} color={colors.textSubtle} />
                )}
              </PressScale>
              {/* RESTRUCTURE (G1b): the message button belongs to the person it messages. */}
              {job.assigned_worker_id && (
                <Button
                  title={`Message ${workerName}`}
                  icon="chatbubble-outline"
                  iconPosition="leading"
                  variant="secondary"
                  palette={emeraldColors}
                  onPress={() =>
                    navigation.navigate('Chat', { jobId: job.id })
                  }
                />
              )}
            </Card>

            {/* The money truth for this job (phase50 ledger). Labels come from
                MoneyText's fixed §H.3 captions — never hand-written here. The
                funding CTA renders from canFundNow ALONE (AUD-P1-02): once at
                assigned, and still at in_progress/completed, because phase58's
                authorize-after-start exists exactly for the worker outrunning
                checkout. It never renders over a held/released/refunded or
                otherwise unclassifiable row — that is the double-charge line. */}
            {statusReadError ? (
              statusReadBanner
            ) : canFundNow ? (
              <Card palette={emeraldColors} style={[styles.paymentCard, isDark && styles.hairlineDark]}>
                <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>PAYMENT NOT PROTECTED YET</Text>
                <Text style={styles.paymentNote}>
                  {workerName} is hired, but the payment isn’t in protection yet.
                  {payment?.status === 'authorized'
                    ? ' It’s authorized — not charged — finish checkout to protect it.'
                    : ''}
                  {/* Derived, not raw (F-012): inside this branch canFundNow
                      holds, so the payment is null/authorized and the raw
                      in_progress/completed statuses map 1:1 onto these
                      derived states. */}
                  {lifecycle === 'in_progress'
                    ? ' The work has started; protecting the payment works exactly the same.'
                    : lifecycle === 'completed'
                      ? ' The work is finished, but the worker can’t be paid until the payment is protected and then released.'
                      : ''}
                  {/* D14: the remaining funding window, in the app's plain
                      voice, off the one countdown formatter. */}
                  {/* B4: close_unpaid_hires closes an assigned job not protected
                      24 hours after the hire, or after a started checkout's window. */}
                  {fundingWindowOpen
                    ? ` The funding window closes ${releaseAtLabel(
                        fundingDueMs as number,
                        serverNowMs()
                      )}${job.status === 'assigned' ? '; if it isn’t protected by then, the job is closed' : ''}.`
                    : job.status === 'assigned'
                      ? ' If it isn’t protected within 24 hours of hiring, the job is closed.'
                      : ''}
                  {!paymentsEnabled
                    ? ' Payments are paused right now — check back shortly to protect it.'
                    : ''}
                </Text>
                {/* D15: the kill switch hides the checkout CTA in every mode —
                    and it is the pinned primary below (2026-09-26). */}
              </Card>
            ) : payment && isHeld(payment) && job.status === 'assigned' ? (
              // Idea 10: fresh from Checkout, the held card gives one soft haptic and a one-second pulse.
              <HeldPulse paymentId={payment.id} heldAt={payment.held_at}>
              <Card palette={emeraldColors} style={[styles.paymentCard, isDark && styles.hairlineDark]}>
                {/* Master 17 rings a shield at the payment card's right. */}
                <View style={[styles.paymentShield, isDark && styles.paymentShieldDark]}>
                  <Ionicons name="shield-outline" size={22} color={isDark ? colors.emerald : colors.mark} />
                </View>
                {/* C4: PAYMENT in every state; the caption carries "Held in protection". */}
                <Text style={[styles.eyebrow, isDark && styles.eyebrowDark, styles.eyebrowGold]}>
                  {paymentEyebrow()}
                </Text>
                {/* Tier A (C2, D-4): the customer's held figure is the row's
                    charge_amount_cents — the agreed price is said beside the
                    title; this is what the card was charged. */}
                <MoneyText
                  cents={customerChargeCents(payment)}
                  state={payment.status}
                  size="lg"
                  refundFailed={isRefundFailed(payment)}
                  refundArranged={isRefundArranged(payment)}
                />
                {/* 2026-09-26 (audit M-6): one money block, both figures named —
                    what the card paid (the charge, above) and the agreed price
                    it protects. */}
                <Text style={styles.paymentNote}>
                  Charged to your card · {formatBudget(job.final_amount_cents ?? job.budget_cents)} agreed price
                </Text>
              </Card>
              </HeldPulse>
            ) : payment && fundingWindowClosed ? (
              // D14 PAST DUE: no checkout CTA (canFundNow refused it — D9), the
              // window closed, and a re-read: once the row is voided a fresh
              // checkout follows. Never a payment into a lapsed row.
              <Card palette={emeraldColors} style={[styles.paymentCard, isDark && styles.hairlineDark]}>
                <View style={[styles.paymentShield, isDark && styles.paymentShieldDark]}>
                  <Ionicons name="shield-outline" size={22} color={isDark ? colors.emerald : colors.mark} />
                </View>
                <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>{paymentEyebrow()}</Text>
                <MoneyText
                  cents={customerChargeCents(payment)}
                  state={payment.status}
                  refundFailed={isRefundFailed(payment)}
                  refundArranged={isRefundArranged(payment)}
                />
                <Text style={styles.paymentNote}>
                  The time to pay ran out, and the app hasn’t seen a payment confirm.
                  Tap Check again in a moment.
                </Text>
                <Button
                  title="Check Again"
                  variant="secondary"
                  palette={emeraldColors}
                  onPress={() => setStatusReadAttempt((attempt) => attempt + 1)}
                />
              </Card>
            ) : payment ? (
              <Card palette={emeraldColors} style={[styles.paymentCard, isDark && styles.hairlineDark]}>
                <View style={[styles.paymentShield, isDark && styles.paymentShieldDark]}>
                  <Ionicons name="shield-outline" size={22} color={isDark ? colors.emerald : colors.mark} />
                </View>
                <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>
                  {paymentEyebrow()}
                </Text>
                <MoneyText
                  cents={customerChargeCents(payment)}
                  state={payment.status}
                  refundQueued={isRefundQueued(payment)}
                  refundFailed={isRefundFailed(payment)}
                  refundArranged={isRefundArranged(payment)}
                  releaseRequested={releaseRequested}
                  issueOpen={!!openDispute}
                  payoutOnItsWay={isPayoutOnItsWay(payment)}
                  cardDispute={payment.cardDispute}
                  counterpartFirstName={workerFirstName}
                />
                {/* A10 (2026-10-03): "on its way" says what it waits for. The transfer lands only
                    once the worker's payout account is enabled; until then the row stays here
                    with release requested, and the worker's own job screen nudges them to set
                    it up. Card path only. Codex R5-A5, R7-A3: only under the one payout rule (never
                    beside a refund of this payment, queued, failed or arranged). */}
                {stripe && isPayoutOnItsWay(payment) ? (
                  <Text style={styles.paymentNote}>
                    The payment reaches {workerFirstName} once their payout account is ready — it
                    shows as released when the transfer lands. If they haven’t set up payouts yet,
                    their job screen asks them to.
                  </Text>
                ) : null}
              </Card>
            ) : null}
            {/* Codex R5-A4: an older row of this job (replaced, then charged late) whose refund
                failed or was arranged, in the cancelled card's own sentences. */}
            {refundIssue ? <Text style={styles.paymentNote}>{moneyNoteFor(refundIssue)}</Text> : null}

            {/* Before/after: the client's own posting photos next to what the
                worker submitted on completion. Rendered as soon as the worker
                marks the job done, so the client reviews the finished work
                here rather than having to ask for it. */}
            {(hasBefore || hasCompletionEvidence) && (
              <Card palette={emeraldColors} style={[styles.evidenceCard, isDark && styles.hairlineDark]}>
                <Text style={[styles.eyebrow, isDark && styles.eyebrowDark]}>WORK EVIDENCE</Text>
                <Text accessibilityRole="header" style={styles.sectionTitle}>
                  {evidenceTitle}
                </Text>
                {job.photos.length > 0 && (
                  <View style={styles.photoGroup}>
                    <Text style={styles.photoGroupLabel}>
                      {hasCompletionEvidence ? 'Before · your photos' : 'Your job photos'}
                    </Text>
                    <ScrollView
                      horizontal
                      showsHorizontalScrollIndicator={false}
                      contentContainerStyle={styles.photoRow}
                    >
                      {job.photos.map((url) => (
                        <Pressable
                          key={url}
                          onPress={() => setViewerUri(url)}
                          accessibilityRole="button"
                          accessibilityLabel="Open before photo"
                        >
                          <RemoteImage uri={url} style={styles.beforeAfterPhoto} />
                        </Pressable>
                      ))}
                    </ScrollView>
                  </View>
                )}

                {job.videos.length > 0 && (
                  <View style={styles.photoGroup}>
                    <Text style={styles.photoGroupLabel}>
                      {hasCompletionEvidence ? 'Before · your video' : 'Your job video'}
                    </Text>
                    <ScrollView
                      horizontal
                      showsHorizontalScrollIndicator={false}
                      contentContainerStyle={styles.photoRow}
                    >
                      {job.videos.map((url) => (
                        <JobVideo key={url} uri={url} label="Job video" />
                      ))}
                    </ScrollView>
                  </View>
                )}

                {completionPhotos.length > 0 && (
                  <View style={styles.photoGroup}>
                    <Text style={styles.photoGroupLabel}>After · finished work</Text>
                    <ScrollView
                      horizontal
                      showsHorizontalScrollIndicator={false}
                      contentContainerStyle={styles.photoRow}
                    >
                      {completionPhotos.map((url) => (
                        <Pressable
                          key={url}
                          onPress={() => setViewerUri(url)}
                          accessibilityRole="button"
                          accessibilityLabel="Open finished work photo"
                        >
                          <RemoteImage uri={url} style={styles.beforeAfterPhoto} />
                        </Pressable>
                      ))}
                    </ScrollView>
                  </View>
                )}

                {completionVideos.length > 0 && (
                  <View style={styles.photoGroup}>
                    <Text style={styles.photoGroupLabel}>After · video</Text>
                    <ScrollView
                      horizontal
                      showsHorizontalScrollIndicator={false}
                      contentContainerStyle={styles.photoRow}
                    >
                      {completionVideos.map((url) => (
                        <JobVideo key={url} uri={url} label="Finished Work" />
                      ))}
                    </ScrollView>
                  </View>
                )}
              </Card>
            )}

            {job.status === 'completed' ? (
              // Phase 6, §9 ordering: with a HELD payment, approval comes
              // FIRST — release the held funds (or report an issue) on screen
              // 36, review & tip on screen 37 only after release. An unfunded
              // or authorized-only ledger is the funding card's job above
              // (canFundNow) — a missing ledger is NOT a settled legacy
              // payment, so nothing here may imply the payment finished,
              // the worker was paid, or review/tip is available merely
              // because the status reads completed (AUD-P1-02). And when the
              // payment/dispute reads FAILED, none of this may render at all —
              // the retry banner above owns that state (F-026).
              statusReadError ? null : payment ? (
                lifecycle === 'disputed' && openDispute ? (
                  <Card palette={emeraldColors} style={[styles.approvalCard, isDark && styles.hairlineDark]}>
                    <Text style={styles.approvalTitle}>Issue Reported</Text>
                    <Text style={styles.noticeText}>
                      {DISPUTE_REASON_LABELS[openDispute.reason]} — the payment
                      stays held while your report is open.
                    </Text>

                  </Card>
                ) : lifecycle === 'awaiting_approval' && payment.cardDispute ? (
                  // S6 (N3): a card dispute stops the approval (release_job_payment refuses it), so the
                  // card says the bank's fact and offers only the report.
                  <Card palette={emeraldColors} style={[styles.approvalCard, isDark && styles.hairlineDark]}>
                    <Text style={styles.approvalTitle}>The Work Is Done</Text>
                    <Text style={styles.noticeText}>
                      {payment.cardDispute === 'open'
                        ? 'Your bank is reviewing a dispute on this charge, so approval is unavailable until the bank decides. If something isn’t right with the work, you can still report the issue.'
                        : 'Your bank decided a dispute on this charge and returned part of it to you. Brazos decides where the rest goes, so approval is unavailable.'}
                    </Text>
                    <Button
                      title="Report an Issue"
                      variant="secondary"
                      palette={emeraldColors}
                      onPress={openApproveOrDispute}
                    />
                  </Card>
                ) : lifecycle === 'awaiting_approval' ? (
                  <Card palette={emeraldColors} style={[styles.approvalCard, isDark && styles.hairlineDark]}>
                    <Text style={styles.approvalTitle}>The Work Is Done — Your Call</Text>
                    {/* Codex R11-A2: a refund of it failed: approval releases nothing; no release sentence. */}
                    {isRefundFailureRecorded(payment) ? null : (
                      <Text style={styles.noticeText}>
                        Review what {workerName} submitted, then approve to release
                        the held funds or report an issue.
                        {approvalDeadline != null && approvalDeadline > serverNowMs()
                          ? ` With no response, the funds release automatically ${releaseAtLabel(approvalDeadline, serverNowMs())}.`
                          : null}
                      </Text>
                    )}
                    <Button
                      title="Report an Issue"
                      variant="secondary"
                      palette={emeraldColors}
                      onPress={openApproveOrDispute}
                    />
                  </Card>
                ) : isReleased(payment) ? (
                  <Card palette={emeraldColors} style={[styles.approvalCard, isDark && styles.hairlineDark]}>
                    {/* Idea 10: fresh, the release pops a tick in beside the title with the success haptic. */}
                    <View style={{ flexDirection: 'row', alignItems: 'center', gap: spacing.sm }}>
                      <Text style={styles.approvalTitle}>Payment Released</Text>
                      <ReleasedTick paymentId={payment.id} releasedAt={payment.released_at} color={colors.emerald} />
                    </View>
                    <Text style={styles.noticeText}>
                      {reviewedByMe === true
                        ? `Settled. You left ${workerFirstName} a review.`
                        : stripe
                          ? `Settled. Leave ${workerFirstName} a review.`
                          : `Settled. Leave ${workerFirstName} a review or a tip.`}
                    </Text>
                  </Card>
                ) : isPayoutOnItsWay(payment) ? (
                  // D23: approved, payout pending. The decision is made; the
                  // review is offered now, and the money copy says on its way
                  // — never released until the transfer lands. Codex R7-A3: no
                  // card beside a refund; the pinned "Leave a review" stays.
                  <Card palette={emeraldColors} style={[styles.approvalCard, isDark && styles.hairlineDark]}>
                    <Text style={styles.approvalTitle}>Work Approved — Payout on Its Way</Text>
                    {/* S6 (decision 4): an automatic approval is never "You approved". */}
                    <Text style={styles.noticeText}>
                      {payment.release_reason === 'auto_approved'
                        ? 'Approved automatically with no issue reported. The payment is on its way to the worker and shows as released when the transfer lands.'
                        : payment.release_reason === 'dispute_resolved'
                          ? 'Approved by a Brazos decision. The payment is on its way to the worker and shows as released when the transfer lands.'
                          : `You approved ${workerName}’s work. The payment is on its way to them and shows as released when the transfer lands.`}
                      {reviewedByMe === true ? null : ' Leave a review whenever you like.'}
                    </Text>
                    {/* S6 (N2): after an automatic approval, until the transfer starts, the server still takes a report and holds the payout (S6b: not after the customer's own approval). */}
                    {canOfferIssueReport(payment, !!openDispute) ? (
                      <Button
                        title="Report an Issue"
                        variant="secondary"
                        palette={emeraldColors}
                        onPress={openApproveOrDispute}
                      />
                    ) : null}
                  </Card>
                ) : null
              ) : // An authorized row landed in the funding card above; any other
              // unheld, unreleased row (refunded, …) shows its MoneyText above
              // and offers nothing here — never a checkout off a row this
              // screen cannot positively classify.
              canFundNow ? null : user && job.assigned_worker_id ? ( // funding card above owns this state
                // No ledger AND no funding path (e.g. an open report on an
                // unfunded job): the pre-payments legacy review, unchanged.
                <ReviewSection
                  key={`${job.id}:${user.id}`}
                  jobId={job.id}
                  reviewerId={user.id}
                  revieweeId={job.assigned_worker_id}
                  revieweeName={workerName}
                  revieweeRole="worker"
                  scrollRef={scrollRef}
                  palette={emeraldColors}
                />
              ) : null
            ) : (
              <Card palette={emeraldColors} style={[styles.noticeCard, isDark && styles.hairlineDark]}>
                <Ionicons name="time-outline" size={20} color={colors.textMuted} />
                <Text style={styles.noticeText}>
                  Waiting for the worker to finish.
                </Text>
              </Card>
            )}
              </>
            )}
          </>
        )}
        {/* A1: cancelling a job that is open with bids, hired, or under way. A job open with no
            bids keeps the owner's Delete (JobOwnerActions) instead. */}
        {job.status === 'assigned' ||
        job.status === 'in_progress' ||
        (job.status === 'open' && !loading && bids.length > 0) ? (
          <Button
            title="Cancel Job"
            variant="destructive"
            palette={emeraldColors}
            onPress={() => void handleCancelJob()}
            loading={cancelling}
            disabled={cancelling || acceptingId !== null}
            accessibilityLabel="Cancel job"
            // P3 (owner): apart from the bids and as wide as the bid card's Accept, in every state.
            style={{ marginHorizontal: offerActionInset(), marginTop: spacing.sm }}
          />
        ) : null}
        </ScrollView>
      </KeyboardAvoid>
      {/* THE ONE DECISION floats at the foot with no plate; the bar steps aside while it shows. */}
      {primaryAction ? (
        <FloatingAction
          title={primaryAction.label}
          onPress={primaryAction.onPress}
          disabled={acceptingId !== null}
        />
      ) : null}

      <PhotoViewer
        visible={!!viewerUri}
        uri={viewerUri}
        onClose={() => setViewerUri(null)}
      />

      <PhotoViewer
        visible={!!avatarUri}
        uri={avatarUri}
        onClose={() => setAvatarUri(null)}
        allowShare={false}
      />

      <ConfirmDialog
        visible={!!pendingAccept}
        title={
          pendingAccept
            ? acceptOfferConfirmTitle(formatBudget(pendingAccept.amount_cents), false)
            : ''
        }
        // A5: the one accept-confirm body, shared with Bid detail (lib/offerCopy.ts).
        message={acceptOfferConfirmMessage({
          quote: acceptQuote
            ? {
                priceLabel: formatBudget(acceptQuote.job_price_cents),
                feeLabel: formatBudget(acceptQuote.customer_fee_cents),
                totalLabel: formatBudget(acceptQuote.total_cents),
              }
            : null,
          savedCardLabel: stripe && savedCard ? cardLabel(savedCard) : null,
        })}
        // #64 (M-17): the confirmation repeats the button's verb and noun; the
        // total it charges is spelled out in the message above. 2026-09-30 (decision C):
        // with the quote, the button itself says what the tap does — "Accept & pay $129".
        confirmText={acceptOfferConfirmText(false, acceptQuote ? formatBudget(acceptQuote.total_cents) : undefined)}
        loading={!!pendingAccept && acceptingId === pendingAccept.id}
        palette={emeraldColors}
        onConfirm={() => {
          // Idea 20: pay at once only when this confirm named the saved card.
          oneTapCardRef.current = stripe && savedCard && acceptQuote ? savedCard.id : null;
          if (pendingAccept) void doAccept(pendingAccept);
        }}
        onCancel={() => setPendingAccept(null)}
      />
      <ConfirmDialog
        visible={!!pendingDecline}
        title={declineOfferConfirmTitle(formatBudget(pendingDecline?.amount_cents ?? null), false)}
        message="This declines this bid. It will no longer be available to accept. They can send a new bid unless the job is filled."
        confirmText={declineOfferActionLabel(false)}
        destructive
        loading={declining}
        palette={emeraldColors}
        onConfirm={() => {
          if (pendingDecline) void doDecline(pendingDecline);
        }}
        onCancel={() => setPendingDecline(null)}
      />
      <CounterOfferSheet
        params={counterSheet}
        onCancel={() => setCounterSheet(null)}
        onSubmitted={() => {
          setCounterSheet(null);
          void refreshBids();
        }}
      />
      {approveSheet !== 'unopened' ? (
        <ApproveOrDispute
          key={job.id}
          job={job}
          presentation="sheet"
          visible={approveSheet === 'open'}
          onClose={() => {
            setApproveSheet('closed');
            // The page re-reads the money and the report as it did on its return from the screen
            // (focus): the same read its poll and retry run.
            setStatusReadAttempt((attempt) => attempt + 1);
          }}
        />
      ) : null}
    </SafeAreaView>
  );
}

const stylesFor = themedStyles((colors: ColorPalette) => {
  const typography = typographyFor(colors);
  return StyleSheet.create({
  safe: {
    flex: 1,
    backgroundColor: colors.background,
  },
  flex: {
    flex: 1,
  },
  content: {
    paddingTop: spacing.sm,
    // Extra clearance below the last card so that, once the review form has
    // been scrolled to the end with the keyboard open, Submit sits clear of
    // the keyboard's top edge rather than flush against it.
    paddingBottom: spacing.xxl,
  },
  jobHero: {
    gap: spacing.lg,
    backgroundColor: colors.mint,
    borderWidth: 1,
    borderColor: colors.mint2,
  },
  // Master 8 draws the hero as a hairlined SURFACE card, not a sage fill;
  // light keeps the approved Heritage sage.
  jobHeroDark: {
    backgroundColor: colors.surface,
    borderColor: colors.border,
  },
  // Every card and divider on masters 8, 16 and 17 is a GOLD hairline. In
  // light the Emerald Trust sage hairline is the approved arrangement, so
  // this is applied per-surface rather than by moving the token.
  hairlineDark: { borderColor: colors.border },
  dividerDark: { borderTopColor: colors.border },
  jobHeroActive: {
    // 4D-B recorded intent, carried out in the 4D-4 sweep: forest was a CARD
    // fill here, and under Prestige forest is the gold primary — a gold card
    // is wrong in both themes. The active hero now sits on surface with a
    // forest (gold in dark) accent border; the hero text tokens below
    // follow (their *Light names date from the forest-fill era).
    backgroundColor: colors.surface,
    borderColor: colors.forest,
  },
  heroTopRow: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    gap: spacing.sm,
  },
  postedAt: {
    ...typography.caption,
    flexShrink: 1,
    textAlign: 'right',
  },
  heroTextLight: {
    color: colors.textMuted,
  },
  heroTitleLight: {
    color: colors.text,
  },
  heroEyebrowLight: {
    color: colors.emerald,
  },
  iconCircle: {
    borderRadius: radius.md,
    // backgroundColor set per-category inline — see JOB_CATEGORY_COLORS.
    alignItems: 'center',
    justifyContent: 'center',
    borderWidth: 1,
    borderColor: colors.border,
  },
  iconCircleDark: {
    backgroundColor: colors.mint,
  },
  jobMetaRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.sm,
  },
  jobTitle: {
    ...typography.title,
    color: colors.ink,
    lineHeight: 34,
  },
  nextStep: {
    ...textScale.callout,
    fontWeight: '700',
    color: colors.emerald,
    marginTop: -spacing.sm,
  },
  jobMeta: {
    flex: 1,
    ...typography.body,
    color: colors.textMuted,
    lineHeight: 21,
  },
  jobFooter: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    paddingTop: spacing.md,
    borderTopWidth: 1,
    borderTopColor: colors.mint2,
  },
  // Eyebrow law: BUDGET / AGREED PRICE is a structural card label, so gold
  // in dark; light keeps the Heritage emerald.
  valueLabel: {
    ...EYEBROW_TYPE,
    color: colors.eyebrow,
  },
  valueLabelDark: { color: colors.eyebrow },
  // Masters 8, 16 and 17 all set the OWNER's own figure in cream, not green —
  // decision 6's emerald covers the marketplace-facing money (EST. PAY, feed
  // prices, Open/live/unread), which is what those examples all are.
  budget: {
    ...typography.heading,
    color: colors.money,
    fontVariant: ['tabular-nums'],
  },
  bidCount: {
    ...typography.label,
    fontFamily: fonts.display,
    fontSize: 16,
    color: colors.emerald,
  },
  ownerActions: {
    borderTopColor: colors.mint2,
  },
  scopeCard: {
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
  },
  timingCard: {
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
  },
  timingRow: {
    flexDirection: 'row',
    alignItems: 'flex-start',
    gap: spacing.sm,
  },
  // Master 16 rings each logistics glyph. 30pt drawn; the row is read-only,
  // so no touch floor applies to it.
  timingGlyph: {
    width: 30,
    height: 30,
    borderRadius: radius.pill,
    alignItems: 'center',
    justifyContent: 'center',
    borderWidth: 1,
    borderColor: colors.border,
  },
  timingGlyphDark: {
    borderColor: withAlpha(colors.emerald, 0.35),
  },
  timingCopy: {
    flex: 1,
    gap: 2,
  },
  timingText: {
    flex: 1,
    fontSize: 15,
    fontWeight: '600',
    color: colors.ink,
    lineHeight: 21,
  },
  timingCaption: {
    ...textScale.footnote,
    fontWeight: '400',
    color: colors.textMuted,
    lineHeight: 17,
  },
  // Every card's section eyebrow on masters 8, 16 and 17 is gold small-caps.
  eyebrow: {
    ...EYEBROW_TYPE,
    color: colors.eyebrow,
  },
  eyebrowDark: { color: colors.eyebrow },
  eyebrowGold: { color: colors.eyebrowGold }, // 2026-09-29 (LUX-LIST-2 #4): one of the 25 labels kept antique gold in light.
  scopeDescription: {
    ...typography.body,
    color: colors.ink,
    fontSize: 16,
    lineHeight: 24,
  },
  scopeTag: {
    alignSelf: 'flex-start',
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.xs,
    paddingHorizontal: spacing.md,
    paddingVertical: spacing.sm,
    borderRadius: radius.pill,
    backgroundColor: colors.mint,
    borderWidth: 1,
    borderColor: colors.border,
  },
  // Masters 8 and 16 both draw the scope chip as a gold OUTLINE, not a sage
  // fill — master 16 keeps its label green, which is the tag vocabulary.
  // Look order 1.2 (2026-11-28): in dark the outline is the mint rim, not gold.
  scopeTagDark: {
    backgroundColor: 'transparent',
    borderColor: withAlpha(colors.emerald, 0.35),
  },
  scopeTagText: {
    ...typography.label,
    color: colors.emerald,
  },
  mediaCard: {
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
  },
  sectionCaption: {
    ...typography.caption,
    color: colors.textMuted,
    marginTop: -spacing.sm,
  },
  noticeCard: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.sm,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
    backgroundColor: colors.mint,
  },
  // LOOK-R L-4c: the past-window notice stacks its line over its button.
  noticeStack: {
    flexDirection: 'column',
    alignItems: 'stretch',
  },
  noticeRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.sm,
  },
  noticeText: {
    flex: 1,
    ...typography.body,
    color: colors.textMuted,
    lineHeight: 21,
  },
  approvalCard: {
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
  },
  approvalTitle: {
    ...typography.heading,
    color: colors.ink,
  },
  sectionTitle: {
    ...typography.heading,
    color: colors.ink,
  },
  bidSectionHeader: {
    flexDirection: 'row',
    alignItems: 'flex-end',
    justifyContent: 'space-between',
  },
  bidSectionTitle: {
    ...typography.heading,
    color: colors.ink,
    marginTop: spacing.xs,
  },
  progressCard: {
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
  },
  workerCard: {
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
  },
  paymentCard: {
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
  },
  paymentNote: {
    ...typography.body,
    color: colors.textMuted,
    lineHeight: 20,
  },
  workerRow: {
    minHeight: 60,
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.md,
    padding: spacing.md,
    // The well's corner (Card level="well"); its fill and rim come from wellStyle.
    borderRadius: radius.md,
  },
  // Master 17's shield sits in a gold ring at the payment card's right.
  paymentShield: {
    position: 'absolute',
    top: spacing.lg,
    right: spacing.lg,
    width: 46,
    height: 46,
    borderRadius: radius.pill,
    alignItems: 'center',
    justifyContent: 'center',
    borderWidth: 1,
    borderColor: colors.gold,
  },
  paymentShieldDark: {
    borderColor: withAlpha(colors.emerald, 0.35),
  },
  workerRowPressed: {
    opacity: 0.72,
  },
  workerText: {
    flex: 1,
    minWidth: 0,
    gap: spacing.xs,
  },
  workerNameRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.sm,
  },
  workerName: {
    ...textScale.headline,
    flexShrink: 1,
    fontWeight: '800',
    color: colors.ink,
  },
  workerMeta: {
    ...typography.label,
    color: colors.textMuted,
  },
  evidenceCard: {
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.mint2,
  },
  photoGroup: {
    gap: spacing.sm,
  },
  photoGroupLabel: {
    ...typography.caption,
    fontWeight: '800',
    color: colors.eyebrow,
    textTransform: 'uppercase',
    letterSpacing: 0.7,
  },
  photoRow: {
    gap: spacing.sm,
  },
  beforeAfterPhoto: {
    width: 150,
    height: 150,
    borderRadius: radius.lg,
    backgroundColor: colors.neutralBg,
  },
  bidList: {
    gap: spacing.md,
  },
  errorBanner: {
    minHeight: 64,
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.md,
    padding: spacing.md,
    borderRadius: radius.lg,
    borderWidth: 1,
    borderColor: colors.danger,
    backgroundColor: colors.dangerBg,
  },
  errorCopy: {
    flex: 1,
    minWidth: 0,
    gap: spacing.xs,
  },
  errorTitle: {
    ...typography.label,
    color: colors.danger,
    fontWeight: '800',
  },
  errorMessage: {
    ...typography.caption,
    color: colors.danger,
    lineHeight: 18,
  },
  retryText: {
    ...typography.label,
    color: colors.danger,
    fontWeight: '800',
  },
  loadingState: {
    alignItems: 'center',
    gap: spacing.md,
    paddingVertical: spacing.xxl,
  },
  loadingText: {
    ...typography.body,
    color: colors.textMuted,
  },
  empty: {
    alignItems: 'center',
    gap: spacing.sm,
    padding: spacing.xxl,
    borderRadius: radius.xl,
    borderWidth: 1,
    borderColor: colors.mint2,
    backgroundColor: colors.surface,
  },
  // Master 8's empty-bids glyph is a ring, not a filled disc: a gold hairline
  // circle over the card's own surface. Light keeps the Heritage sage fill.
  emptyIcon: {
    width: 72,
    height: 72,
    borderRadius: radius.pill,
    backgroundColor: colors.mint,
    alignItems: 'center',
    justifyContent: 'center',
    marginBottom: spacing.sm,
    borderWidth: 1,
    borderColor: colors.border,
  },
  emptyIconDark: {
    backgroundColor: 'transparent',
    borderColor: withAlpha(colors.emerald, 0.35),
  },
  emptyTitle: {
    ...typography.heading,
    color: colors.ink,
  },
  emptyText: {
    ...typography.body,
    color: colors.textMuted,
    textAlign: 'center',
    lineHeight: 21,
    maxWidth: 300,
  },
  retryButton: {
    minWidth: 150,
    marginTop: spacing.sm,
  },
  cancelledCard: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.md,
    borderRadius: radius.xl,
    borderColor: colors.neutralBg,
    backgroundColor: colors.neutralBg,
  },
  cancelledIcon: {
    width: 44,
    height: 44,
    borderRadius: radius.pill,
    alignItems: 'center',
    justifyContent: 'center',
    backgroundColor: colors.background,
  },
  cancelledTitle: {
    ...typography.subheading,
    color: colors.ink,
    fontWeight: '800',
  },
  cancelledText: {
    ...typography.body,
    color: colors.textMuted,
    lineHeight: 21,
  },
  missingState: {
    flex: 1,
    alignItems: 'center',
    justifyContent: 'center',
    gap: spacing.md,
    padding: spacing.xl,
  },
  missingIcon: {
    width: 72,
    height: 72,
    borderRadius: radius.pill,
    alignItems: 'center',
    justifyContent: 'center',
    backgroundColor: colors.mint,
    marginBottom: spacing.xs,
  },
  missingTitle: {
    ...typography.heading,
    color: colors.ink,
    textAlign: 'center',
  },
  missingText: {
    ...typography.body,
    color: colors.textMuted,
    textAlign: 'center',
    lineHeight: 22,
    maxWidth: 300,
  },
  missingButton: {
    width: '100%',
    maxWidth: 300,
    marginTop: spacing.sm,
  },
  });
});
