import { useCallback, useEffect, useRef, useState } from 'react';
import {
  ActivityIndicator,
  Animated,
  Linking,
  Platform,
  Pressable,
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
import * as ImagePicker from 'expo-image-picker';
import { Button } from '../components/Button';
import { Card } from '../components/Card';
import { EntranceView } from '../components/EntranceView';
import { useEntered } from '../hooks/useEntrance';
import { Chip } from '../components/Chip';
import { LATE_CHOICES, isLateDay } from '../lib/runningLate';
import { invalidateJobs } from '../lib/queryClient';
import { HeldPulse, ReleasedTick } from '../components/MoneyMoment';
import { JobProgress } from '../components/JobProgress';
import { JobVideo } from '../components/JobVideo';
import { PhotoViewer } from '../components/PhotoViewer';
import { ReviewSection } from '../components/ReviewSection';
import { ScreenHeader } from '../components/ScreenHeader';
import { StatusBadge } from '../components/StatusBadge';
import { goBackOrHome, navigateAcrossTabs } from '../lib/navigationRef';
import { PayoutNudge } from '../components/PayoutNudge';
import { useAuth } from '../hooks/useAuth';
import { useJob } from '../hooks/useJob';
import { useReducedMotion } from '../hooks/useReducedMotion';
import { USE_NATIVE_DRIVER } from '../lib/motion';
import { alertAsync, confirmAsync } from '../lib/dialog';
import { RepeatNote } from '../components/RepeatNote';
import { useJobSeries } from '../hooks/useJobSeries';
import { dropSeriesWorker } from '../lib/jobSeries';
import { userMessage } from '../lib/errorMessage';
import { Sentry } from '../lib/observability/sentry';
import {
  arrivalWindowLabel,
  cancelJob,
  categoryAccent,
  completionPhotosOf,
  completionVideosOf,
  fetchJobLocation,
  formatBudget,
  JOB_CATEGORY_ICONS,
  JOB_CATEGORY_LABELS,
  markWorkerArrival,
  reportRunningLate,
  updateJobStatus,
  type JobPrivateLocation,
} from '../lib/jobs';
import { fetchProfileById, type Profile } from '../lib/profiles';
import { paymentsMode } from '../lib/adapters/payments';
import { bookedDayCancelLine, isBookedDayRefusal, noShowConfirm, paymentEyebrow, workerCancelConfirm } from '../lib/moneyCopy';
import { workerReceivesCents } from '../lib/earningsMath';
import { isPayoutOnItsWay, isRefundArranged, isRefundFailed, noShowReportable } from '../lib/paymentRules';
import { serverNowMs } from '../lib/serverClock';
import {
  brazosFeeCents,
  fetchJobPaymentState,
  isCancellationFeeKept,
  isHeld,
  isRefundQueued,
  isReleased,
  isReleaseRequested,
  PAYOUT_SETUP_NOTICE,
  payoutSetupNotice,
  workerTakeCents,
  type Payment,
  type PayoutsStatus,
} from '../lib/payments';
import { fetchMyPayoutsStatus } from '../lib/payments/stripe';
import { fetchOpenJobDispute } from '../lib/disputes';
import {
  JOB_LIFECYCLE_LABELS,
  STAGE_TRACK,
  deriveJobLifecycle,
  isLiveJob,
  isRefundFailureRecorded,
  jobPillLabel,
  nextWorkerStep,
  releaseAtLabel,
  releaseDeadlineMs,
  trackStepIndex,
} from '../lib/jobLifecycle';
import { MoneyText } from '../ui/primitives/MoneyText';
import { FloatingAction, useScrollClearance } from '../ui/primitives';
import {
  deleteJobPhoto,
  rejectionForPickedVideo,
  uploadCompletionVideo,
  uploadJobPhoto,
} from '../lib/storage';
import { PICKER_MEDIA_OPTIONS } from '../lib/pickerOptions';
import { uploadErrorMessage } from '../lib/uploadRules';
import type { MyJobsStackNavigation, MyJobsStackParamList } from '../lib/navigation';
import { SPINNER_STATE, ScreenStateView } from '../ui/templates/ScreenStates';

/** The stepper's crossfade into a done stage (2026-09-27, the Lux remake, ruling 14). */
const STAGE_FILL_MS = 220;
import {
  EYEBROW_TYPE,
  radius,
  spacing,
  textScale,
  themedStyles,
  useThemeColors,
  wellStyle,
  withAlpha,
  type ColorPalette,
  screenGround,
  slopRoom,
  touchSlop,
} from '../lib/theme';
import { titleCase } from '../lib/titleCase';

/** The done-photo ⨯ button: drawn 30, slopped to 44 (E3), and its row makes room for that slop
 *  (E3 review: a ScrollView rejects a touch outside its own frame). */
const PHOTO_REMOVE = 30;
const PHOTO_REMOVE_ROOM = slopRoom(PHOTO_REMOVE);

/** Same cap as a job posting's photos, for consistency. */
const MAX_DONE_PHOTOS = 5;
/** One clip is the evidence; a second is a second opinion nobody asked for.
 *  Matches the cap transition_job_status() enforces server-side (phase35). */
const MAX_DONE_VIDEOS = 1;

/** mm:ss for a picked clip's length, so the worker can see what they attached. */
function formatDuration(ms: number): string {
  const total = Math.round(ms / 1000);
  return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, '0')}`;
}

export function WorkerJobScreen() {
  const { palette: colors, isDark } = useThemeColors();
  const styles = stylesFor(colors);
  // RUN T2 (C12) — THE WORKER'S ACTIVE JOB, ITS OWN FOUR. Each dial falls back
  // to the value this file drew before it existed, spelled here and nowhere
  // else; the two token-backed ones take the `theme.*` scale this file imports
  // spacing/radius from. `photoHeight` reaches BOTH photo boxes — the one the
  // worker just picked and the ones already sent — because they are the same
  // proof at two moments and drew the same 180.
  const contentPadding = spacing.lg;
  const contentGap = spacing.lg;
  const iconCircleSize = 44;
  const photoHeight = 180;
  // emerald(3): the floating pill's real footprint.
  const navClearance = useScrollClearance();
  const navigation = useNavigation<MyJobsStackNavigation>();
  const { params } = useRoute<RouteProp<MyJobsStackParamList, 'WorkerJob'>>();
  const { user } = useAuth();
  const { job, loading, error, refresh } = useJob(params.jobId);
  // Look order 1.6: the cards arrive in reading order, once (hooks/useEntrance.ts useEntered).
  const cardsEntered = useEntered(!!job);

  const [client, setClient] = useState<Profile | null>(null);
  // Uploaded completion photos, held as public URLs so the preview and the
  // final write use exactly the same values (upload happens on pick, not on
  // submit, so a slow upload never blocks marking the job done).
  const [donePhotos, setDonePhotos] = useState<string[]>([]);
  const [uploadingPhoto, setUploadingPhoto] = useState(false);
  // The single completion clip, held the same way: uploaded on pick, so the
  // job is never marked complete referencing something not yet in storage.
  const [doneVideo, setDoneVideo] = useState<{ url: string; durationMs: number | null } | null>(
    null
  );
  const [uploadingVideo, setUploadingVideo] = useState(false);
  const [working, setWorking] = useState(false);
  const [viewerUri, setViewerUri] = useState<string | null>(null);
  // Handed to ReviewSection so focusing its comment field can lift the card
  // clear of the keyboard — the review card is the last thing in this list.
  const scrollRef = useRef<ScrollView>(null);

  useEffect(() => {
    if (!job?.client_id) return;
    let active = true;
    fetchProfileById(job.client_id).then(({ data }) => {
      if (active) setClient(data);
    });
    return () => {
      active = false;
    };
  }, [job?.client_id]);

  const isWorker = !!user && job?.assigned_worker_id === user.id;
  const clientName = client?.full_name ?? 'the customer';
  // Idea 14: a visit of a repeating job this worker gets first — its line, and "Drop future visits".
  // RLS answers with no row once they are not the series' worker, and the note is gone.
  const { series, setSeries } = useJobSeries(job?.series_id);
  const [droppingSeries, setDroppingSeries] = useState(false);
  async function handleDropSeries() {
    if (!series || droppingSeries) return;
    const ok = await confirmAsync({
      title: 'Drop future visits?',
      message: `${clientName} will post the next visits for bids. This visit stays yours.`,
      confirmText: 'Drop Future Visits',
      destructive: true,
    });
    if (!ok) return;
    setDroppingSeries(true);
    const { error: dropError } = await dropSeriesWorker(series.id);
    // F13: an own mutation — the cached hub and feed are out of date.
    invalidateJobs();
    setDroppingSeries(false);
    if (dropError) {
      await alertAsync('Could not drop the visits', userMessage(dropError));
      return;
    }
    setSeries(null);
  }
  // Idea 5's "Dana was told ✓" — the first name, as a person would say it.
  const clientFirstName = client?.full_name?.trim().split(/\s+/)[0] || 'Your customer';

  // The job's ledger row: the hired worker is the payee, so RLS
  // grants this read, and the card below shows the honest §H.3 state — held
  // is held, released is released, never "paid" beyond the truth. Read
  // through job_payment_state() (phase51) so the 72h auto-release clock is
  // checked whenever the worker looks. Re-read on focus so the customer's
  // checkout/approval on their side shows up when the worker returns here.
  const [payment, setPayment] = useState<Payment | null>(null);
  // A failed ledger read is not "no payment": the cancel confirms say nothing about money until one landed.
  const [paymentRead, setPaymentRead] = useState(false);
  const [issueOpen, setIssueOpen] = useState(false);
  // 2026-09-28 (LUX-LIST-64 #63, audit M-14) — the stored payout state, read on
  // the card path only, so an approved payment
  // that is waiting on the worker's own setup says so. A failed read is null,
  // and null says nothing — the card is then today's.
  const [payouts, setPayouts] = useState<PayoutsStatus | null>(null);
  useFocusEffect(
    useCallback(() => {
      let active = true;
      if (paymentsMode !== 'stripe') return;
      fetchMyPayoutsStatus().then(({ data }) => {
        if (active) setPayouts(data);
      });
      return () => {
        active = false;
      };
    }, [])
  );
  useFocusEffect(
    useCallback(() => {
      let active = true;
      if (!job || job.status === 'open') return;
      fetchJobPaymentState(job.id).then(({ data, error: paymentError }) => {
        if (active && !paymentError) {
          setPayment(data);
          setPaymentRead(true);
        }
      });
      fetchOpenJobDispute(job.id).then(({ data, error: disputeError }) => {
        if (active && !disputeError) setIssueOpen(!!data);
      });
      return () => {
        active = false;
      };
    }, [job?.id, job?.status])
  );

  // M-3 — the exact address (job_locations), so the stage screen can say where
  // the job is and open directions. RLS grants the hired worker this read and
  // nobody else; the screen is the worker's own job surface.
  const [location, setLocation] = useState<JobPrivateLocation | null>(null);
  const [marking, setMarking] = useState<'en_route' | 'arrived' | null>(null);
  useFocusEffect(
    useCallback(() => {
      let active = true;
      if (!job || !isLiveJob(job)) return;
      fetchJobLocation(job.id).then(({ data, error: locationError }) => {
        if (active && !locationError) setLocation(data);
      });
      return () => {
        active = false;
      };
    }, [job?.id, job?.status])
  );

  // A4 wiring (A4): a refusal reads as the server wrote it; before the job's day (trip_day) one line
  // follows it, pointing to the worker's own Cancel This Job for a real change of date.
  function refusalText(error: { message?: string | null }): string {
    const text = userMessage(error);
    return isBookedDayRefusal(error) ? `${text} ${bookedDayCancelLine(clientFirstName)}` : text;
  }

  async function handleStart() {
    setWorking(true);
    const { error } = await updateJobStatus(params.jobId, 'in_progress');
    // F13: an own mutation — the cached hub and feed are out of date.
    invalidateJobs();
    setWorking(false);
    if (error) {
      await alertAsync('Could not start job', refusalText(error));
      return;
    }
    await refresh();
  }

  /**
   * A1 — the worker's two exits, both through cancel_job(): cancelling the job (the customer is
   * refunded in full) and reporting a customer no-show (a claim that moves no money by itself).
   * The ref is the double-tap guard; the state only draws the spinner.
   */
  const exitingRef = useRef(false);
  const [exiting, setExiting] = useState<'worker_cancelled' | 'customer_no_show' | null>(null);
  async function handleExit(reason: 'worker_cancelled' | 'customer_no_show') {
    if (exitingRef.current || !job) return;
    exitingRef.current = true;
    setExiting(reason);
    try {
      const paid: 'held' | 'unpaid' | 'unknown' = !paymentRead
        ? 'unknown'
        : payment && isHeld(payment)
          ? 'held'
          : !payment || payment.status === 'unfunded' || payment.status === 'authorized'
            ? 'unpaid'
            : 'unknown';
      const copy = (reason === 'worker_cancelled' ? workerCancelConfirm : noShowConfirm)({
        customerFirstName: clientFirstName,
        paid,
      });
      const ok = await confirmAsync({ ...copy, destructive: true });
      if (!ok) return;
      const { error: cancelError } = await cancelJob(job.id, reason);
      // F13: an own mutation — the cached hub and feed are out of date.
      invalidateJobs();
      if (cancelError) {
        await alertAsync(
          reason === 'worker_cancelled' ? 'Could not cancel the job' : 'Could not report the no-show',
          userMessage(cancelError)
        );
      }
      await refresh();
    } finally {
      exitingRef.current = false;
      setExiting(null);
    }
  }

  /**
   * 2026-09-30 (idea 5) — RUNNING LATE, ONE TAP: a chip tells the customer and moves the arrival
   * time (report_running_late()). The latest tap wins; the job comes back with it.
   */
  const [reportingLate, setReportingLate] = useState<number | null>(null);
  async function handleLate(minutes: (typeof LATE_CHOICES)[number]) {
    if (reportingLate != null) return;
    setReportingLate(minutes);
    const { error: lateError } = await reportRunningLate(params.jobId, minutes);
    // F13: an own mutation — the cached hub and feed are out of date.
    invalidateJobs();
    setReportingLate(null);
    if (lateError) {
      await alertAsync('Could not tell them', userMessage(lateError));
      return;
    }
    await refresh();
  }

  /** The two one-way declarations, the same mark_worker_arrival() calls
   *  Route & arrival makes. Nothing tracks a location. */
  async function handleMark(step: 'en_route' | 'arrived') {
    if (marking) return;
    setMarking(step);
    const { error: markError } = await markWorkerArrival(params.jobId, step);
    // F13: an own mutation — the cached hub and feed are out of date.
    invalidateJobs();
    setMarking(null);
    if (markError) {
      await alertAsync('Could not update your status', refusalText(markError));
      return;
    }
    await refresh();
  }

  /** Directions in Apple Maps to the exact address — the phone's own app, no
   *  location is read or shared by this screen. */
  async function openDirections(address: string) {
    const query = encodeURIComponent(address);
    const url = Platform.OS === 'ios' ? `maps://?daddr=${query}` : `https://maps.apple.com/?daddr=${query}`;
    try {
      await Linking.openURL(url);
    } catch {
      await alertAsync('Could not open Maps', 'Copy the address and paste it into your maps app instead.');
    }
  }

  const photoSlots = MAX_DONE_PHOTOS - donePhotos.length;
  const videoSlots = doneVideo ? 0 : MAX_DONE_VIDEOS;
  const canAddMedia = photoSlots > 0 || videoSlots > 0;
  const uploadingMedia = uploadingPhoto || uploadingVideo;

  /**
   * One "Add Photos or Video" control rather than two pickers: the worker
   * opens the library once and picks whatever shows the finished job best —
   * photos, a clip, or both. Everything over a limit is refused with a reason,
   * and everything under it is still kept, so a rejected extra never costs the
   * worker the files they actually wanted.
   */
  async function pickCompletionMedia() {
    if (!canAddMedia) return;

    const result = await ImagePicker.launchImageLibraryAsync({
      ...PICKER_MEDIA_OPTIONS,
      mediaTypes: ['images', 'videos'],
      allowsMultipleSelection: true,
      selectionLimit: photoSlots + videoSlots,
    });
    if (result.canceled || result.assets.length === 0) return;

    const images = result.assets.filter((a) => a.type !== 'video');
    const clips = result.assets.filter((a) => a.type === 'video');
    // Every reason something was left out, collected and reported once at the
    // end — one clear summary beats a sequence of interrupting alerts.
    const skipped: string[] = [];

    const acceptedImages = images.slice(0, photoSlots);
    if (images.length > acceptedImages.length) {
      skipped.push(
        `Only ${MAX_DONE_PHOTOS} photos can be attached, so ${
          images.length - acceptedImages.length
        } weren’t added.`
      );
    }

    if (acceptedImages.length > 0) {
      setUploadingPhoto(true);
      const uploaded: string[] = [];
      let failures = 0;
      let lastError: unknown = null;
      for (const asset of acceptedImages) {
        const { url, error: uploadError } = await uploadJobPhoto(params.jobId, asset);
        if (uploadError || !url) {
          failures++;
          lastError = uploadError;
        } else uploaded.push(url);
      }
      setUploadingPhoto(false);

      if (uploaded.length > 0) {
        setDonePhotos((prev) => [...prev, ...uploaded].slice(0, MAX_DONE_PHOTOS));
      }
      if (failures > 0) {
        skipped.push(
          `${failures} ${failures === 1 ? 'photo' : 'photos'} couldn’t be uploaded. ${uploadErrorMessage(lastError)}`
        );
      }
    }

    if (clips.length > 0) {
      if (videoSlots === 0) {
        skipped.push('Only one video can be attached, so the clip wasn’t added.');
      } else {
        if (clips.length > 1) {
          skipped.push('Only one video can be attached, so the first clip was used.');
        }
        const clip = clips[0];
        const rejection = rejectionForPickedVideo(clip);
        if (rejection) {
          skipped.push(rejection.message);
        } else {
          setUploadingVideo(true);
          const { url, error: uploadError } = await uploadCompletionVideo(
            params.jobId,
            clip
          );
          setUploadingVideo(false);
          // Only a successful upload is kept, so the job can never be completed
          // referencing something that is not in storage.
          if (uploadError || !url) {
            skipped.push(`The video couldn’t be uploaded. ${uploadErrorMessage(uploadError)}`);
          } else {
            setDoneVideo({ url, durationMs: clip.duration ?? null });
          }
        }
      }
    }

    if (skipped.length > 0) {
      await alertAsync('Some files weren’t added', skipped.join('\n\n'));
    }
  }

  function removeDonePhoto(url: string) {
    setDonePhotos((prev) => prev.filter((p) => p !== url));

    // Unlike PostJobScreen's photos, donePhotos never holds anything already
    // saved to the job — it only ever starts empty and fills with fresh
    // uploads from this completion attempt, so every removal here is always
    // safe to clean up from storage immediately.
    deleteJobPhoto(url).then(({ error }) => {
      if (error) {
        console.error('[WorkerJobScreen] deleteJobPhoto failed', error);
        Sentry?.captureException(error, { extra: { site: 'WorkerJobScreen.removeDonePhoto' } });
      }
    });
  }

  /** Same rule as removeDonePhoto: nothing here is referenced by the job row
   *  yet, so the object is safe to remove from storage right away. */
  function removeDoneVideo() {
    const url = doneVideo?.url;
    setDoneVideo(null);
    if (!url) return;
    deleteJobPhoto(url).then(({ error }) => {
      if (error) {
        console.error('[WorkerJobScreen] delete completion video failed', error);
        Sentry?.captureException(error, { extra: { site: 'WorkerJobScreen.removeDoneVideo' } });
      }
    });
  }

  async function handleComplete() {
    // An upload still in flight would be dropped by the write below, so the
    // button is disabled for it — this is the belt to that braces.
    if (uploadingMedia) return;

    // R6c (D-14 / D6): at least one PHOTO is required to mark the job
    // complete — it is what the customer approves against, and
    // transition_job_status refuses without one. So no call is made with an
    // empty gallery: the reason is said, and the same picker is offered. A
    // video alone is not a photo. Should the RPC refuse anyway, its own
    // sentence is shown below, unchanged.
    if (donePhotos.length === 0) {
      const addNow = await confirmAsync({
        title: 'Add a Photo of the Finished Work',
        message:
          'At least one photo of the finished work is required to mark this job complete — it’s what the customer approves against. Add one now?',
        confirmText: 'Add Photos',
      });
      if (addNow) await pickCompletionMedia();
      return; // Let them review what was picked, then tap Mark complete again.
    }

    setWorking(true);
    const { error } = await updateJobStatus(
      params.jobId,
      'completed',
      donePhotos,
      doneVideo ? [doneVideo.url] : []
    );
    // F13: an own mutation — the cached hub and feed are out of date.
    invalidateJobs();
    setWorking(false);
    if (error) {
      await alertAsync('Could not complete job', userMessage(error));
      return;
    }
    setDonePhotos([]);
    setDoneVideo(null);
    await refresh();
  }

  // M-3 — THE STAGE. Where the worker is on the canonical track (P3-31: the
  // one derivation, read here and nowhere re-decided): 0 hired, 1 on the way,
  // 2 arrived, 3 working, 4 done. While the job is live the screen is one
  // pinned primary that is always the NEXT step — the same one-way calls
  // Route & arrival and the old cards made — instead of two cards of equal
  // weight and a status the worker had to find.
  const lifecycle = job ? deriveJobLifecycle({ job, payment, hasOpenDispute: issueOpen }) : null;
  const track = lifecycle ? trackStepIndex(lifecycle) : -1;
  const live = !!job && isWorker && isLiveJob(job);
  // M-27 — hired is not paid. Until the customer's payment is protected the
  // primary is the conversation, not the trip. A8 (2026-10-03): starting is
  // not offered at all until the payment is held — transition_job_status()
  // refuses assigned → in_progress on an unheld row
  // (supabase/migrations/20260925000000_job_completions.sql), so "Start
  // anyway" could only ever fail.
  // F6: the step is decided once, in lib/jobLifecycle.ts; this screen maps it to words and a handler.
  const step = live && job ? nextWorkerStep({ job, held: !!payment && isHeld(payment) }) : null;
  const awaitingProtection = step === 'message';
  const stageAction: { title: string; onPress: () => void; loading: boolean; disabled?: boolean } | null =
    !step || !job
      ? null
      : step === 'message'
        ? { title: `Message ${clientName}`, onPress: () => navigation.navigate('Chat', { jobId: job.id }), loading: false }
      : step === 'complete'
        ? { title: 'Mark Complete', onPress: handleComplete, loading: working, disabled: uploadingMedia }
        : step === 'en_route'
          ? { title: 'I’m on My Way', onPress: () => void handleMark('en_route'), loading: marking === 'en_route', disabled: marking !== null || working }
          : step === 'arrived'
            ? { title: 'I’m Here', onPress: () => void handleMark('arrived'), loading: marking === 'arrived', disabled: marking !== null || working }
            : { title: 'Start Job', onPress: handleStart, loading: working, disabled: marking !== null };
  // Declaring the trip is optional, never a gate: before arriving, "Start job"
  // stays one tap away under the primary — once the payment is held (A8).
  // G2 RESTRUCTURE: only a real next step (on my way, here, start, complete) floats; hired and not
  // yet paid has none, so the bar stays and the GETTING THERE card's Message is the way to talk.
  const floatingStep = stageAction && !awaitingProtection ? stageAction : null;
  const beforeArrival = step === 'en_route' || step === 'arrived';
  const canSkipToStart = beforeArrival;
  const addressLine = location?.address_line ?? null;
  // Idea 6: arriving from the reminder's Route button, the directions open once the address is known.
  const routedRef = useRef(false);
  useEffect(() => {
    if (params.intent !== 'route' || routedRef.current || !addressLine || job?.id !== params.jobId) return;
    routedRef.current = true;
    void openDirections(addressLine);
    // Once per visit; openDirections is this screen's own.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [params.intent, addressLine, job?.id]);
  const windowLabel = job ? arrivalWindowLabel(job) : null;
  // C1b: the stepper names the four stages after the hire, in the one vocabulary.
  const STAGES = STAGE_TRACK.slice(1);
  // 2026-09-27 (the Lux remake, ruling 14): the stepper's dots and connectors
  // fill with a short native-driver crossfade as the job moves on — one
  // opacity per stage, the done fill drawn over the idle ring; reduced motion
  // jumps to the end state.
  const reducedMotion = useReducedMotion();
  const stageFills = useRef(
    STAGES.map((_, index) => new Animated.Value(track >= index + 1 ? 1 : 0)),
  ).current;
  useEffect(() => {
    stageFills.forEach((fill, index) => {
      const toValue = track >= index + 1 ? 1 : 0;
      if (reducedMotion !== false) {
        fill.setValue(toValue);
        return;
      }
      Animated.timing(fill, {
        toValue,
        duration: STAGE_FILL_MS,
        useNativeDriver: USE_NATIVE_DRIVER,
      }).start();
    });
  }, [stageFills, track, reducedMotion]);

  // #63 — the ONE rule (payoutSetupNotice): the card path, a read status that
  // is not enabled, this held stripe row approved. Null everywhere else.
  const waitingOnSetup = payment ? payoutSetupNotice(payouts, [payment]) !== null : false;
  // A4 wiring (A4): a cancelled job whose payment is still held with no refund and no fee directed
  // (a suspended customer's started job, a no-show claim). Brazos decides; the card promises nothing.
  // A2-M5 T3: "directed nowhere" as the server's own list has it (payment_attention, job_closed_money_held):
  // held, no refund, no transfer and no release asked. The worker's job_payment_state row carries all four.
  const heldForReview =
    lifecycle === 'cancelled' &&
    !!payment &&
    isHeld(payment) &&
    !isRefundQueued(payment) &&
    (payment.transfer_cents ?? 0) === 0 &&
    !isReleaseRequested(payment);
  // S6 (N1): a released payout of which part or all was taken back: the worker's figure is what stayed
  // (job_payment_facts net_transferred_cents), and the caption says it was taken back.
  const netKept =
    !!payment && isReleased(payment) && payment.netTransferredCents != null && payment.netTransferredCents < workerTakeCents(payment)
      ? payment.netTransferredCents
      : null;

  const paymentCard =
    isWorker && payment && job ? (
      // Idea 10: freshly protected, the card gives one soft haptic and a one-second pulse; freshly
      // released, a tick pops in beside the eyebrow with the success haptic.
      <HeldPulse paymentId={payment.id} heldAt={isHeld(payment) ? payment.held_at : null}>
      <Card style={styles.paymentCard}>
        {/* Masters 6 and 7 set a large outlined shield-check here. */}
        <View style={styles.paymentShield} pointerEvents="none">
          <Ionicons
            name="shield-checkmark-outline"
            size={54}
            color={isDark ? colors.gold : colors.emerald}
          />
        </View>
        {/* D23: a held row the customer approved (release_requested_at set) is approved —
            the payout is on its way; MoneyText keeps the row's real
            status, and nothing here says released before it is. */}
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: spacing.xs }}>
        <Text style={[styles.paymentEyebrow, isDark && styles.paymentEyebrowDark, isHeld(payment) && !isRefundQueued(payment) && !isReleaseRequested(payment) && !isReleased(payment) && styles.eyebrowGold]}>
          {/* C4: PAYMENT in every state; the caption under the take says which. */}
          {paymentEyebrow()}
        </Text>
        {isReleased(payment) ? (
          <ReleasedTick paymentId={payment.id} releasedAt={payment.released_at} color={isDark ? colors.gold : colors.emerald} size={18} />
        ) : null}
        </View>
        {/* B23: the figure a worker reads as "yours" is what the row puts in their hands
            (workerReceivesCents): the take on a live job, the cancellation fee or nothing on a
            row sent home. A2-M5 4d-1: a cancelled job held for Brazos's review has no such figure
            yet (Brazos decides it). Its one fact stands there instead: the customer's payment, held,
            in the breakdown row's own words; no fee and no take. */}
        {heldForReview ? (
          payment.charge_amount_cents != null ? (
            <View style={styles.heldFact}>
              <MoneyText cents={payment.charge_amount_cents} state={payment.status} captionHidden />
              <Text style={styles.heldFactLabel}>Customer’s Payment · Held</Text>
            </View>
          ) : null
        ) : (
          <MoneyText
            cents={netKept ?? workerReceivesCents({ ...payment, job_status: job.status }, workerTakeCents)}
            state={payment.status}
            payoutTakenBack={netKept == null ? null : netKept === 0 ? 'all' : 'part'}
            cardDispute={payment.cardDispute}
            releaseRequested={isReleaseRequested(payment)}
            issueOpen={issueOpen}
            waitingOnPayoutSetup={waitingOnSetup}
            // Codex R7-A3: no payout or refund promised beside a failed or arranged refund.
            refundFailed={isRefundFailed(payment)}
            refundArranged={isRefundArranged(payment)}
            // Final sweep: the cancellation shape outranks every held sentence
            // (lib/paymentRules.ts) — a cancelled job's row is money going home.
            refundQueued={isRefundQueued(payment)}
            feeKept={isCancellationFeeKept(payment)}
            // Codex R8-A1: the payout and the fee are promised under the fact; a fee sent says so.
            payoutOnItsWay={isPayoutOnItsWay(payment)}
            feeSent={!!payment.released_at}
          />
        )}
        <Text style={styles.paymentNote}>
          {(() => {
            // A7: the disputed/awaiting fork comes from THE derivation
            // point; the money predicates stay payment vocabulary.
            const lifecycle = deriveJobLifecycle({ job, payment, hasOpenDispute: issueOpen });
            // Final sweep: a cancelled job first — its row is the ledger's
            // cancellation shape (refund queued, or the late-cancel fee), and
            // none of the live sentences below may describe it.
            if (lifecycle === 'cancelled') {
              if (isCancellationFeeKept(payment)) {
                // Codex R8-A1: the fee is promised under the fact, or once its transfer was sent.
                return isPayoutOnItsWay(payment) || !!payment.released_at
                  ? `This job was cancelled late. The cancellation fee is on its way to you; the rest goes back to ${clientName}.`
                  : 'This job was cancelled late.';
              }
              if (isRefundQueued(payment) || payment.status === 'refunded' || payment.status === 'partially_refunded') {
                return `This job was cancelled. ${clientName}’s payment goes back to them.`;
              }
              // A4 wiring (A4): still held with no refund and no fee directed (a suspended customer's
              // started job, a no-show claim): Brazos decides, and nothing is called refunded or paid.
              if (heldForReview) return 'This job’s payment is held until Brazos reviews it.';
              return 'This job was cancelled. Nothing is held for it.';
            }
            // A2 (P8-16): a release from a dispute decision is Brazos's, not the customer's approval.
            const approvedBy = payment.release_reason === 'dispute_resolved' ? 'Brazos decided the report' : `${clientName} approved the finished work`;
            if (isReleased(payment)) {
              return payment.release_reason === 'auto_approved'
                ? 'Released automatically with no response from the customer.'
                : `${approvedBy} and the payment was released.`;
            }
            if (lifecycle === 'disputed') {
              // Codex R12-A1: a refund of it failed: withdrawing or resolving the report sends no payout.
              const issue = `${clientName} reported an issue, which holds the funds while it’s open.`;
              if (isRefundFailureRecorded(payment)) return issue;
              return `${issue} Sort it out together in chat — release resumes when the report is withdrawn or resolved.`;
            }
            // Codex R7-A3: approved, then a refund directed to the customer (a decision keeps the approval
            // time). A never-approved row with a refund queued is R7-A3b, the owner's call: unchanged.
            if (isReleaseRequested(payment) && isRefundQueued(payment) && !isCancellationFeeKept(payment)) {
              return `${clientName}’s payment goes back to them.`;
            }
            if (isPayoutOnItsWay(payment) && waitingOnSetup) {
              return payment.release_reason === 'auto_approved'
                ? `Approved automatically with no response from ${clientName}. ${PAYOUT_SETUP_NOTICE}`
                : `${approvedBy}. ${PAYOUT_SETUP_NOTICE}`;
            }
            if (isPayoutOnItsWay(payment)) {
              return payment.release_reason === 'auto_approved'
                ? `Approved automatically with no response from ${clientName}. Your payout is on its way and shows as released when the transfer lands.`
                : `${approvedBy}. Your payout is on its way and shows as released when the transfer lands.`;
            }
            // Codex R7-A3: approved, but a refund of it failed or was arranged another way: the approval alone.
            if (isReleaseRequested(payment)) {
              return payment.release_reason === 'auto_approved'
                ? `Approved automatically with no response from ${clientName}.`
                : `${approvedBy}.`;
            }
            // S6b: the customer cannot approve now (an admin decides): the review sentence, not "waiting".
            if (payment.reviewHold) return 'This job’s payment is held until Brazos reviews it.';
            if (lifecycle === 'awaiting_approval') {
              // Codex R11-A2: a refund of it failed: neither approval nor the clock sends the payout.
              const waiting = `Waiting on ${clientName} to approve the finished work.`;
              // A4 wiring (P1): the server's release time (release_due_at). None, or one already passed
              // (the timer runs every 10 minutes), promises no time: the first sentence alone.
              const releaseAt = isRefundFailureRecorded(payment) ? null : releaseDeadlineMs(job);
              const now = serverNowMs();
              if (releaseAt == null || releaseAt <= now) return waiting;
              return `${waiting} If they don’t respond, the funds release automatically ${releaseAtLabel(releaseAt, now)}.`;
            }
            if (isHeld(payment)) {
              return `${clientName} placed the funds in protection. They’re released only after the finished work is approved.`;
            }
            // G1-4: refunded after the work: the money went home. The unpaid sentence only where
            // nothing was charged (an allow-list; 'pending' is the enum's legacy label, outside
            // PaymentStatus); any other status (partly refunded, unknown) says nothing here.
            if (payment.status === 'refunded') return `${clientName}’s payment goes back to them.`;
            return ['unfunded', 'pending', 'authorized', 'failed', 'voided'].includes(payment.status)
              ? 'The customer hasn’t paid yet. Nothing is held for this job.'
              : null;
          })()}
        </Text>
        {/* #63 (M-14) — one tap to Payouts, where the setup is (it was three). */}
        {waitingOnSetup ? (
          <View style={styles.payoutNudge}>
            <PayoutNudge
              // Final sweep: on a late cancellation the money still travelling is the fee
              // (transfer_cents), never the whole take. Codex R8-A1: the card's own figure
              // (workerReceivesCents), so a fee row whose refund landed (partially_refunded) names the fee.
              cents={workerReceivesCents({ ...payment, job_status: job.status }, workerTakeCents)}
              onPress={() => navigateAcrossTabs('Profile', 'Payouts', {})}
            />
          </View>
        ) : null}
        {/* R6c (D7): the three-line breakdown, off the row's own
            columns, once the customer's charge has actually landed
            (held or later) — never on an unfunded row. Card path
            only. A2-M5 4d-1: none while held for review; the held payment stands in the hero place. */}
        {!heldForReview &&
        paymentsMode === 'stripe' &&
        payment.charge_amount_cents != null &&
        ((isHeld(payment) && !isRefundQueued(payment)) || isReleased(payment)) ? (
          <View style={styles.breakdown}>
            <View style={styles.breakdownRow}>
              {/* A2 — held is held: the money is the customer's until it is
                  released, so "paid" is never written on a held row. */}
              <Text style={styles.breakdownLabel}>
                {isHeld(payment) ? 'Customer’s Payment · Held' : 'Customer Paid'}
              </Text>
              <Text style={styles.breakdownValue}>
                {formatBudget(payment.charge_amount_cents)}
              </Text>
            </View>
            <View style={styles.breakdownRow}>
              <Text style={styles.breakdownLabel}>Protection Fee</Text>
              <Text style={styles.breakdownValue}>{formatBudget(brazosFeeCents(payment))}</Text>
            </View>
            <View style={styles.breakdownRow}>
              <Text style={styles.breakdownStrongLabel}>You Get</Text>
              <Text style={styles.breakdownStrongValue}>
                {formatBudget(workerTakeCents(payment))}
              </Text>
            </View>
          </View>
        ) : null}
      </Card>
      </HeldPulse>
    ) : null;

  return (
    // M-3 — the tab bar owns the bottom inset (tests/layout.test.mjs); the floating
    // next step keeps the pill's offset itself.
    <SafeAreaView style={[styles.safe, screenGround(colors, isDark)]} edges={['top']}>
      <ScreenHeader title="Job Details" onBack={goBackOrHome} />

      {error ? <Text style={styles.error}>{error}</Text> : null}

      {loading ? (
        <ScreenStateView state={SPINNER_STATE} />
      ) : !job ? (
        <View style={styles.center}>
          <Text style={styles.muted}>Job not found.</Text>
        </View>
      ) : (
        <>
        <KeyboardAvoid
          style={styles.flex}
          behavior={Platform.OS === 'ios' ? 'padding' : undefined}
        >
        <ScrollView
          ref={scrollRef}
          contentContainerStyle={[
            styles.content,
            { padding: contentPadding, gap: contentGap },
            floatingStep ? { paddingBottom: contentGap } : { paddingBottom: navClearance },
          ]}
          keyboardShouldPersistTaps="handled"
          // Swiping the list down puts the keyboard away, so it never has to
          // be dismissed by hunting for empty space to tap.
          keyboardDismissMode="on-drag"
          showsVerticalScrollIndicator={false}
        >
          <EntranceView index={0} skip={cardsEntered}>
            <Card>
              <View style={styles.jobHeader}>
                {/* Master 6: a sage squircle behind a gold hairline, glyph in
                    gold; light keeps the per-category accent pair. */}
                <View
                  style={[
                    styles.iconCircle,
                    { width: iconCircleSize, height: iconCircleSize },
                    // G2: a well in dark (never a lit tile inside the lit card); light keeps the category colour.
                    isDark
                      ? wellStyle(colors, isDark)
                      : { backgroundColor: categoryAccent(job.category).bg },
                  ]}
                >
                  <CategoryGlyph
                    name={JOB_CATEGORY_ICONS[job.category] ?? 'ellipsis-horizontal'}
                    size={22}
                    color={isDark ? colors.emerald : categoryAccent(job.category).icon}
                    filled={!isDark}
                    bare
                  />
                </View>
                {/* G2: the status pill sits on its own line above the title in every state, so a long
                    pill ("Awaiting payment") never squeezes the title or the place line. */}
                <View style={styles.jobHeaderText}>
                  <StatusBadge status={job.status} label={lifecycle ? jobPillLabel(lifecycle, payment?.status) : undefined} />
                  <Text style={styles.jobTitle} numberOfLines={2}>
                    {job.title}
                  </Text>
                  <Text style={styles.jobMeta}>
                    {JOB_CATEGORY_LABELS[job.category] ?? job.category}
                    {job.location ? ` · ${job.location}` : ''}
                  </Text>
                </View>
              </View>
              <View style={styles.jobFooter}>
                <Text style={styles.amount}>
                  {formatBudget(job.final_amount_cents ?? job.budget_cents)}
                </Text>
                <Text style={styles.muted}>for {clientName}</Text>
              </View>
              {series ? (
                <View style={styles.repeatWrap}>
                  <RepeatNote series={series} perspective="worker" busy={droppingSeries} onEnd={() => void handleDropSeries()} />
                </View>
              ) : null}
            </Card>
          </EntranceView>

          {live ? (
            <>
              {/* M-3 — GETTING THERE, above the fold: where, when, and the
                  person, before anything else. The address opens directions;
                  the timeline behind the two declarations stays one tap away
                  on Route & arrival. */}
              <EntranceView index={1} skip={cardsEntered}>
                <Card style={styles.thereCard}>
                  <View style={styles.thereHead}>
                    <Text style={[styles.stageEyebrow, isDark && styles.stageEyebrowDark]}>GETTING THERE</Text>
                    {/* The client, one compact tap away beside the facts. */}
                    <PressScale
                      onPress={() => navigation.navigate('Chat', { jobId: job.id })}
                      hitSlop={8}
                      style={({ pressed }) => [styles.messagePill, pressed && styles.pressed]}
                      accessibilityRole="button"
                      accessibilityLabel={`Message ${clientName}`}
                    >
                      <Ionicons name="chatbubble-outline" size={15} color={colors.emerald} />
                      <Text style={styles.messagePillText}>Message</Text>
                    </PressScale>
                  </View>
                  {addressLine || job.location ? (
                    <PressScale
                      haptic={false}
                      onPress={addressLine ? () => void openDirections(addressLine) : undefined}
                      disabled={!addressLine}
                      style={({ pressed }) => [styles.thereRow, pressed && styles.pressed]}
                      accessibilityRole={addressLine ? 'button' : undefined}
                      accessibilityLabel={addressLine ? `Directions to ${addressLine}` : undefined}
                    >
                      <Ionicons name="location-outline" size={20} color={colors.emerald} />
                      <View style={styles.thereCopy}>
                        <Text style={styles.thereText} selectable>
                          {addressLine ?? job.location}
                        </Text>
                        <Text style={styles.thereCaption}>
                          {addressLine
                            ? 'Shared: you were hired.'
                            : 'The customer hasn’t added an exact address — ask in chat.'}
                        </Text>
                      </View>
                      {addressLine ? (
                        <View style={styles.directions}>
                          <Ionicons name="navigate-outline" size={16} color={colors.emerald} />
                          <Text style={styles.directionsText}>Directions</Text>
                        </View>
                      ) : null}
                    </PressScale>
                  ) : null}
                  {windowLabel ? (
                    <View style={styles.thereRow}>
                      <Ionicons name="time-outline" size={20} color={colors.emerald} />
                      <View style={styles.thereCopy}>
                        <Text style={styles.thereText}>{windowLabel}</Text>
                        <Text style={styles.thereCaption}>The arrival window the customer asked for.</Text>
                      </View>
                    </View>
                  ) : null}
                </Card>
              </EntranceView>

              {/* M-3 — ONE STAGE BLOCK. The two cards ("Route & arrival" and
                  "Ready to start?") are one stepper whose next step is the
                  pinned button below. */}
              <EntranceView index={2} skip={cardsEntered}>
                <Card style={styles.stageCard}>
                  {/* F20: the head is a heading. Route & arrival repeated this screen, so it is gone. */}
                  <View style={styles.stageHead} accessibilityRole="header">
                    <View style={styles.thereCopy}>
                      <Text style={[styles.stageEyebrow, isDark && styles.stageEyebrowDark, styles.eyebrowGold]}>YOUR PROGRESS</Text>
                      <Text style={styles.stageTitle}>{lifecycle ? titleCase(JOB_LIFECYCLE_LABELS[lifecycle]) : ''}</Text>
                    </View>
                  </View>
                  <View style={styles.stepper}>
                    {STAGES.map((label, index) => {
                      const done = track >= index + 1;
                      const current = track === index;
                      return (
                        <View key={label} style={styles.stepperItem}>
                          <View style={styles.stepperTrack}>
                            {/* 2026-09-27 (the Lux remake, ruling 14): the done fill of each
                                connector and dot crossfades in on the native driver
                                (`stageFills`) rather than snapping. */}
                            <View style={[styles.stepperLine, index === 0 && styles.stepperLineHidden]}>
                              <Animated.View style={[styles.stepperLineFill, { opacity: stageFills[index] }]} />
                            </View>
                            <View style={[styles.stepperDot, done && styles.stepperDotDone, current && styles.stepperDotCurrent]}>
                              <Animated.View style={[styles.stepperDotFill, { opacity: stageFills[index] }]} />
                              {done ? <Ionicons name="checkmark" size={12} color={colors.onPrimary} /> : null}
                            </View>
                            <View style={[styles.stepperLine, index === STAGES.length - 1 && styles.stepperLineHidden]}>
                              <Animated.View
                                style={[styles.stepperLineFill, { opacity: stageFills[Math.min(index + 1, STAGES.length - 1)] }]}
                              />
                            </View>
                          </View>
                          <Text style={[styles.stepperLabel, (done || current) && styles.stepperLabelOn]} numberOfLines={1}>
                            {titleCase(label)}
                          </Text>
                        </View>
                      );
                    })}
                  </View>
                  {/* 2026-09-30 (idea 5): before arriving, three chips say how late — one tap tells the
                      customer and moves the arrival time; the words then say they were told. */}
                  {beforeArrival && isLateDay(job.scheduled_date, new Date(serverNowMs())) ? (
                    <View style={styles.lateBlock}>
                      <Text style={[styles.lateLabel, job.late_minutes != null && styles.lateLabelTold]} numberOfLines={1}>
                        {job.late_minutes != null ? `${clientFirstName} was told ✓` : 'Running late?'}
                      </Text>
                      <View style={styles.lateRow}>
                      {LATE_CHOICES.map((minutes) => (
                        <Chip
                          key={minutes}
                          label={`${minutes} min`}
                          variant="filter"
                          // The Fable review: chosen the moment it is tapped (the reply only confirms it),
                          // in the same size as every other one-tap answer in the app.
                          selected={(reportingLate ?? job.late_minutes) === minutes}
                          onPress={() => void handleLate(minutes)}
                          accessibilityLabel={`Running ${minutes} minutes late`}
                          accessibilityHint={`Tells ${clientName} and moves your arrival time`}
                        />
                      ))}
                      </View>
                    </View>
                  ) : null}
                  <Text style={styles.stageNote}>
                    {awaitingProtection
                      ? `Waiting for ${clientName} to protect the payment. If it isn’t protected within 24 hours of the hire, the job is closed. Until it’s held, sort out the details in chat.`
                      : `Each tap tells ${clientName} where things stand — nothing tracks your location.`}
                  </Text>
                  {/* G2 RESTRUCTURE: the optional shortcut sits with the stages it skips, so the
                      floating next step stands alone at the foot. */}
                  {canSkipToStart ? (
                    <PressScale
                      onPress={handleStart}
                      disabled={working || marking !== null}
                      hitSlop={8}
                      style={({ pressed }) => [styles.skipLink, pressed && styles.pressed]}
                      accessibilityRole="button"
                      accessibilityLabel="Already There? Start the Job"
                    >
                      <Text style={styles.skipLinkText}>Already There? Start the Job</Text>
                    </PressScale>
                  ) : null}
                </Card>
              </EntranceView>

              {/* A10 (2026-10-03): the nudge at the hire — before any payment row exists — so
                  the payout account is ready by the time the money is, instead of the customer
                  watching "payout on its way" while nothing can land. Card path only; gone once
                  enabled; the held-row PayoutNudge above takes over once there is a figure. */}
              {live && paymentsMode === 'stripe' && payouts !== null && payouts !== 'enabled' && !waitingOnSetup ? (
                <Pressable
                  onPress={() => navigateAcrossTabs('Profile', 'Payouts', {})}
                  style={({ pressed }) => [styles.linkRow, pressed && styles.pressed]}
                  accessibilityRole="button"
                  accessibilityLabel="Set Up Payouts"
                  accessibilityHint="Opens Payouts so the payment can reach you"
                >
                  <Ionicons name="wallet-outline" size={20} color={colors.emerald} />
                  <Text style={styles.linkRowText}>Set Up Payouts</Text>
                  <Ionicons name="chevron-forward" size={18} color={colors.textMuted} />
                </Pressable>
              ) : null}

              {job.status === 'in_progress' ? (
                <Card>
                  <Text style={styles.actionTitle}>Finish Up</Text>
                  {/* C8: the counter says the limit and the line by the button
                      says a photo is required — this hint says neither again. */}
                  <Text style={styles.actionText}>
                    Add photos of the finished work, plus one short video if you
                    like — then mark it complete.
                  </Text>

                  {doneVideo && (
                    <View style={styles.videoWrap}>
                      <JobVideo uri={doneVideo.url} label="Finished Work" />
                      <Pressable
                        style={styles.photoRemove}
                        onPress={removeDoneVideo}
                        hitSlop={touchSlop(30, 30)}
                        accessibilityRole="button"
                        accessibilityLabel="Remove video"
                      >
                        <Ionicons name="close" size={16} color={colors.onPrimary} />
                      </Pressable>
                      <Text style={styles.mediaCount}>
                        Video attached
                        {doneVideo.durationMs != null
                          ? ` · ${formatDuration(doneVideo.durationMs)}`
                          : ''}
                      </Text>
                    </View>
                  )}

                  {donePhotos.length > 0 && (
                    <ScrollView
                      horizontal
                      showsHorizontalScrollIndicator={false}
                      contentContainerStyle={styles.donePhotoRow}
                      style={styles.donePhotoScroll}
                    >
                      {donePhotos.map((url) => (
                        <View key={url} style={styles.photoWrap}>
                          <Pressable
                            onPress={() => setViewerUri(url)}
                            accessibilityRole="imagebutton"
                            accessibilityLabel="Open photo"
                          >
                            <RemoteImage uri={url} style={[styles.photo, { height: photoHeight }]} />
                          </Pressable>
                          <Pressable
                            style={styles.photoRemove}
                            onPress={() => removeDonePhoto(url)}
                            hitSlop={touchSlop(PHOTO_REMOVE, PHOTO_REMOVE)}
                            accessibilityRole="button"
                            accessibilityLabel="Remove photo"
                          >
                            <Ionicons name="close" size={16} color={colors.onPrimary} />
                          </Pressable>
                        </View>
                      ))}
                    </ScrollView>
                  )}

                  {canAddMedia && (
                    <PressScale
                      style={styles.photoPicker}
                      onPress={pickCompletionMedia}
                      disabled={uploadingMedia}
                      accessibilityRole="button"
                      accessibilityLabel="Add photos or video of the finished work"
                    >
                      {uploadingMedia ? (
                        <ActivityIndicator size="small" color={colors.primary} />
                      ) : (
                        <Ionicons name="camera-outline" size={22} color={colors.primary} />
                      )}
                      <Text style={styles.photoPickerText}>
                        {uploadingMedia ? 'Uploading…' : 'Add Photos or Video'}
                      </Text>
                    </PressScale>
                  )}

                  {(donePhotos.length > 0 || doneVideo) && (
                    <Text style={styles.mediaCount}>
                      {donePhotos.length}/{MAX_DONE_PHOTOS} photos
                      {doneVideo ? ' · 1 video' : ''}
                    </Text>
                  )}
                  {donePhotos.length === 0 && (
                    <Text style={styles.mediaCount}>
                      A photo of the finished work is required to mark it complete.
                    </Text>
                  )}
                </Card>
              ) : null}

              {/* The payment drops below the stage while the job is live. */}
              {paymentCard}

              {/* A1: the worker's way out. "Customer wasn't there" shows only when cancel_job()
                  would accept it (noShowReportable mirrors its four gates). */}
              {isWorker ? (
                <View style={styles.exitRow}>
                  {job && noShowReportable({ job, nowMs: serverNowMs() }) ? (
                    <Button
                      title="Customer Wasn’t There"
                      variant="quiet"
                      size="sm"
                      onPress={() => void handleExit('customer_no_show')}
                      loading={exiting === 'customer_no_show'}
                      disabled={exiting !== null || working}
                    />
                  ) : null}
                  <Button
                    title="Cancel This Job"
                    variant="destructive"
                    size="sm"
                    onPress={() => void handleExit('worker_cancelled')}
                    loading={exiting === 'worker_cancelled'}
                    disabled={exiting !== null || working}
                  />
                </View>
              ) : null}
            </>
          ) : (
            <>
              <EntranceView index={1} skip={cardsEntered}>
                <Card>
                  <JobProgress status={job.status} />
                </Card>
              </EntranceView>

              {paymentCard}

              {isWorker && (
                <Button
                  title={`Message ${clientName}`}
                  icon="chatbubble-outline"
                  iconPosition="leading"
                  variant="quiet"
                  onPress={() => navigation.navigate('Chat', { jobId: job.id })}
                />
              )}

              {!isWorker ? (
                <Card style={styles.noticeCard}>
                  <Ionicons name="lock-closed-outline" size={20} color={colors.textMuted} />
                  <Text style={styles.noticeText}>
                    You’re not the assigned worker for this job.
                  </Text>
                </Card>
              ) : job.status === 'completed' ? (
                <>
                  {completionPhotosOf(job).length > 0 || completionVideosOf(job).length > 0 ? (
                    <Card>
                      <Text style={styles.actionTitle}>Finished Work</Text>
                      {completionPhotosOf(job).length > 0 && (
                        <ScrollView
                          horizontal
                          showsHorizontalScrollIndicator={false}
                          contentContainerStyle={styles.donePhotoRow}
                          style={styles.donePhotoScroll}
                        >
                          {completionPhotosOf(job).map((url) => (
                            <Pressable
                              key={url}
                              onPress={() => setViewerUri(url)}
                              accessibilityRole="imagebutton"
                              accessibilityLabel="Open photo"
                            >
                              <RemoteImage uri={url} style={[styles.donePhoto, { height: photoHeight }]} />
                            </Pressable>
                          ))}
                        </ScrollView>
                      )}
                      {completionVideosOf(job).length > 0 && (
                        <ScrollView
                          horizontal
                          showsHorizontalScrollIndicator={false}
                          contentContainerStyle={styles.donePhotoRow}
                          style={styles.donePhotoScroll}
                        >
                          {completionVideosOf(job).map((url) => (
                            <JobVideo key={url} uri={url} label="Finished Work" />
                          ))}
                        </ScrollView>
                      )}
                    </Card>
                  ) : null}

                  {user && (
                    <ReviewSection
                      key={`${job.id}:${user.id}`}
                      jobId={job.id}
                      reviewerId={user.id}
                      revieweeId={job.client_id}
                      revieweeName={clientName}
                      revieweeRole="customer"
                      scrollRef={scrollRef}
                    />
                  )}
                </>
              ) : (
                <Card style={styles.noticeCard}>
                  <Ionicons name="information-circle-outline" size={20} color={colors.textMuted} />
                  <Text style={styles.noticeText}>
                    This job is {job.status.replace(/_/g, ' ')}.
                  </Text>
                </Card>
              )}
            </>
          )}
        </ScrollView>
        </KeyboardAvoid>

        {/* M-3 — THE ONE PRIMARY: always the next step, never two buttons of equal weight.
            G2 RESTRUCTURE: it floats with no plate (ui/primitives/FloatingAction) and the bar
            steps aside while the job is live. */}
        {floatingStep ? (
          <FloatingAction
            title={floatingStep.title}
            onPress={floatingStep.onPress}
            loading={floatingStep.loading}
            disabled={floatingStep.disabled}
          />
        ) : null}
        </>
      )}

      <PhotoViewer
        visible={!!viewerUri}
        uri={viewerUri}
        onClose={() => setViewerUri(null)}
      />
    </SafeAreaView>
  );
}

const stylesFor = themedStyles((colors: ColorPalette) =>
  StyleSheet.create({
  // G2: the way out sits apart, behind a hairline, smaller than the one main action.
  exitRow: {
    gap: spacing.sm,
    marginTop: spacing.sm,
    paddingTop: spacing.lg,
    borderTopWidth: StyleSheet.hairlineWidth,
    borderTopColor: colors.border,
  },
  // M-3 — the stage screen: getting there, your progress, and the one pinned
  // primary.
  thereCard: {
    gap: spacing.md,
  },
  thereHead: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    gap: spacing.md,
  },
  messagePill: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.xs,
    minHeight: 32,
    paddingHorizontal: spacing.md,
    borderRadius: radius.pill,
    borderWidth: 1,
    borderColor: colors.border,
  },
  messagePillText: {
    ...textScale.label,
    fontWeight: '700',
    color: colors.emerald,
  },
  thereRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.md,
  },
  thereCopy: {
    flex: 1,
    gap: 2,
  },
  thereText: {
    ...textScale.callout,
    fontWeight: '700',
    color: colors.ink,
  },
  thereCaption: {
    ...textScale.footnote,
    fontWeight: '400',
    color: colors.textMuted,
  },
  directions: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.xs,
    minHeight: 36,
    paddingHorizontal: spacing.md,
    borderRadius: radius.pill,
    borderWidth: 1,
    borderColor: colors.border,
  },
  directionsText: {
    ...textScale.label,
    fontWeight: '700',
    color: colors.emerald,
  },
  stageEyebrow: {
    ...EYEBROW_TYPE,
    color: colors.eyebrow,
  },
  stageEyebrowDark: { color: colors.eyebrow },
  eyebrowGold: { color: colors.eyebrowGold }, // 2026-09-29 (LUX-LIST-2 #4): one of the 25 labels kept antique gold in light.
  stageCard: {
    gap: spacing.md,
  },
  stageHead: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.md,
  },
  // G2: the stage is the page's one status line, in the title step.
  stageTitle: {
    ...textScale.title,
    color: colors.ink,
  },
  stepper: {
    flexDirection: 'row',
  },
  stepperItem: {
    flex: 1,
    alignItems: 'center',
    gap: spacing.xs,
  },
  stepperTrack: {
    flexDirection: 'row',
    alignItems: 'center',
    alignSelf: 'stretch',
  },
  stepperLine: {
    flex: 1,
    height: 2,
    backgroundColor: colors.border,
  },
  stepperLineHidden: {
    backgroundColor: 'transparent',
  },
  // The done fill of a connector, crossfaded over the idle line.
  stepperLineFill: {
    ...StyleSheet.absoluteFillObject,
    backgroundColor: colors.primary,
  },
  stepperDot: {
    width: 22,
    height: 22,
    borderRadius: 11,
    borderWidth: 2,
    borderColor: colors.border,
    alignItems: 'center',
    justifyContent: 'center',
  },
  stepperDotDone: {
    borderColor: colors.primary,
  },
  // The done fill of a dot, crossfaded inside its ring.
  stepperDotFill: {
    ...StyleSheet.absoluteFillObject,
    borderRadius: 9,
    backgroundColor: colors.primary,
  },
  stepperDotCurrent: {
    borderColor: colors.primary,
  },
  stepperLabel: {
    ...textScale.footnote,
    color: colors.textMuted,
  },
  stepperLabelOn: {
    fontWeight: '800',
    color: colors.ink,
  },
  stageNote: {
    ...textScale.body,
    color: colors.textMuted,
  },
  // Idea 5: the words over the three chips, so a longer "<name> was told ✓" and the chosen chip's
  // check never push a chip to a second line (the row wraps only for very large type).
  lateBlock: {
    gap: spacing.sm,
  },
  lateRow: {
    flexDirection: 'row',
    flexWrap: 'wrap',
    alignItems: 'center',
    gap: spacing.sm,
  },
  lateLabel: {
    ...textScale.label,
    fontWeight: '700',
    color: colors.ink,
  },
  lateLabelTold: {
    color: colors.emerald,
  },
  linkRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.md,
    minHeight: 52,
    paddingHorizontal: spacing.lg,
    borderRadius: radius.lg,
    borderWidth: 1,
    borderColor: colors.border,
    backgroundColor: colors.surface,
  },
  linkRowText: {
    flex: 1,
    ...textScale.callout,
    fontWeight: '700',
    color: colors.ink,
  },
  skipLink: {
    alignSelf: 'center',
    minHeight: 36,
    justifyContent: 'center',
  },
  skipLinkText: {
    ...textScale.label,
    fontWeight: '700',
    color: colors.textMuted,
  },
  pressed: {
    opacity: 0.7,
  },
  paymentCard: {
    gap: spacing.sm,
  },
  // Eyebrow law: a structural card label is gold small-caps.
  paymentEyebrow: {
    ...EYEBROW_TYPE,
    color: colors.eyebrow,
  },
  paymentEyebrowDark: { color: colors.eyebrow },
  // Masters 6 and 7 set a large outlined shield-check against the payment
  // card's copy — decoration beside a claim the words already make.
  paymentShield: {
    position: 'absolute',
    top: spacing.lg,
    right: spacing.lg,
    alignItems: 'center',
    justifyContent: 'center',
  },
  paymentNote: {
    ...textScale.body,
    color: colors.textMuted,
  },
  // A2-M5 4d-1: the held payment in the hero place, its words where MoneyText puts a caption.
  heldFact: {
    gap: spacing.xs / 2,
  },
  heldFactLabel: {
    ...textScale.caption,
    color: colors.textMuted,
  },
  // #63 — the nudge sits under the note, above the breakdown.
  payoutNudge: {
    marginTop: spacing.sm,
  },
  // R6c (D7): the breakdown rows under the payment note.
  breakdown: {
    marginTop: spacing.sm,
    paddingTop: spacing.sm,
    gap: spacing.xs,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  breakdownRow: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    gap: spacing.md,
  },
  breakdownLabel: {
    ...textScale.body,
    color: colors.textMuted,
  },
  breakdownValue: {
    ...textScale.body,
    fontWeight: '700',
    color: colors.ink,
    fontVariant: ['tabular-nums'],
  },
  breakdownStrongLabel: {
    ...textScale.control,
    fontWeight: '800',
    color: colors.ink,
  },
  breakdownStrongValue: {
    ...textScale.control,
    fontWeight: '800',
    color: colors.money,
    fontVariant: ['tabular-nums'],
  },
  safe: {
    flex: 1,
    backgroundColor: colors.background,
  },
  flex: {
    flex: 1,
  },
  center: {
    flex: 1,
    alignItems: 'center',
    justifyContent: 'center',
  },
  content: {
    // Extra clearance below the last card so that, once the review form has
    // been scrolled to the end with the keyboard open, Submit sits clear of
    // the keyboard's top edge rather than flush against it.
    paddingBottom: spacing.xxl,
  },
  jobHeader: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.md,
  },
  iconCircle: {
    borderRadius: radius.md,
    // backgroundColor set per-category inline — see JOB_CATEGORY_COLORS.
    alignItems: 'center',
    justifyContent: 'center',
    borderWidth: 1,
    borderColor: colors.border,
  },
  jobHeaderText: {
    flex: 1,
    gap: spacing.xs,
  },
  // Decision 9: card titles and prices are display type.
  jobTitle: {
    ...textScale.title,
    color: colors.ink,
  },
  jobMeta: {
    ...textScale.body,
    color: colors.textMuted,
  },
  jobFooter: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    marginTop: spacing.md,
    paddingTop: spacing.md,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  // Idea 14: the repeating job's line under the price, behind the same hairline.
  repeatWrap: {
    marginTop: spacing.md,
    paddingTop: spacing.md,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  amount: {
    ...textScale.heading,
    letterSpacing: 0,
    color: colors.money,
  },
  muted: {
    ...textScale.body,
    color: colors.textMuted,
  },
  actionTitle: {
    ...textScale.title,
    color: colors.ink,
  },
  actionText: {
    ...textScale.body,
    color: colors.textMuted,
    marginTop: spacing.xs,
  },
  photoPicker: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'center',
    gap: spacing.sm,
    marginTop: spacing.lg,
    paddingVertical: spacing.lg,
    borderRadius: radius.md,
    borderWidth: 1,
    borderColor: colors.primary,
    borderStyle: 'dashed',
    backgroundColor: colors.primarySoft,
  },
  photoPickerText: {
    ...textScale.body,
    color: colors.primary,
    fontWeight: '700',
  },
  photoWrap: {
    marginTop: spacing.lg,
    position: 'relative',
  },
  videoWrap: {
    marginTop: spacing.lg,
    alignSelf: 'flex-start',
    position: 'relative',
  },
  mediaCount: {
    ...textScale.body,
    color: colors.textMuted,
    marginTop: spacing.sm,
  },
  photo: {
    // Fixed width, not '100%'. These tiles live inside a HORIZONTAL
    // ScrollView, whose content container has no bounded width for a
    // percentage to resolve against — the just-uploaded completion photos
    // were laying out at zero width because of it. Matches donePhoto below
    // so the preview and the saved gallery are the same size — RUN T2 (C12)
    // keeps that true by pointing BOTH at the one height dial.
    width: 240,
    borderRadius: radius.md,
    backgroundColor: colors.border,
  },
  photoRemove: {
    position: 'absolute',
    top: spacing.sm,
    right: spacing.sm,
    width: PHOTO_REMOVE,
    height: PHOTO_REMOVE,
    borderRadius: PHOTO_REMOVE / 2,
    backgroundColor: withAlpha(colors.text, 0.6),
    alignItems: 'center',
    justifyContent: 'center',
  },
  donePhoto: {
    width: 240,
    borderRadius: radius.md,
    backgroundColor: colors.border,
  },
  // E3 review: the row makes room for the ⨯ buttons' slop (margin out, padding back), and its own
  // gap above is kept net of that room — an edge margin beats marginVertical — so nothing drawn moves.
  donePhotoScroll: {
    ...PHOTO_REMOVE_ROOM.scroller,
    marginTop: spacing.md - PHOTO_REMOVE_ROOM.slop,
  },
  donePhotoRow: {
    gap: spacing.sm,
    ...PHOTO_REMOVE_ROOM.content,
  },
  noticeCard: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.sm,
  },
  noticeText: {
    flex: 1,
    ...textScale.body,
    color: colors.textMuted,
  },
  error: {
    color: colors.danger,
    backgroundColor: colors.dangerBg,
    paddingHorizontal: spacing.lg,
    paddingVertical: spacing.sm + 2,
    ...textScale.body,
  },
  }),
);
