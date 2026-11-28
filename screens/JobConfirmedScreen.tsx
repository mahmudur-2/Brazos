import { useCallback, useEffect, useState } from 'react';
import { StyleSheet, Text, View } from 'react-native';
import { useFocusEffect, useNavigation, useRoute, type RouteProp } from '@react-navigation/native';
import { Avatar } from '../components/Avatar';
import { Card } from '../components/Card';
import { SuccessScreen } from '../ui/templates/SuccessScreen';
import { MoneyText } from '../ui/primitives/MoneyText';
import { DetailScreen } from '../ui/templates/DetailScreen';
import type { ScreenState } from '../ui/templates/ScreenStates';
import { fetchJobPayment, isHeld, type Payment } from '../lib/payments';
import { customerChargeCents, isRefundArranged, isRefundFailed, isRefundQueued } from '../lib/paymentRules';
import { invalidateJobs } from '../lib/queryClient';
import { fetchProfileById, type Profile } from '../lib/profiles';
import { arrivalWindowLabel } from '../lib/jobs';
import type { MyJobsStackNavigation, MyJobsStackParamList } from '../lib/navigation';
import { spacing, textScale, themedStyles, useThemeColors, type ColorPalette } from '../lib/theme';
import { userMessage } from '../lib/errorMessage';
import { goBackOrHome } from '../lib/navigationRef';

/**
 * Screen 32 — Job Confirmed. Renders its confirmation ONLY after the state it
 * claims actually exists: the ledger row must read `held`. Reached any other
 * way (deep link, stale stack), it shows the truthful current state and
 * points back at checkout instead of celebrating something that didn't
 * happen.
 *
 * The next milestone stays inside what is real: the schedule the customer
 * set, messaging the hired worker (Phase-7-independent — chat already
 * exists), and the promise that funds stay protected. No fabricated
 * "worker is on the way" progress — that's Phase 6's real machinery.
 */
export function JobConfirmedScreen() {
  const { palette: colors } = useThemeColors();
  const styles = stylesFor(colors);
  const navigation = useNavigation<MyJobsStackNavigation>();
  const { params } = useRoute<RouteProp<MyJobsStackParamList, 'JobConfirmed'>>();
  const job = params.job;
  // F13: every funding path lands here (the card poll, the recheck), so this
  // is where the cached hub learns the payment is held.
  useEffect(() => {
    invalidateJobs();
  }, []);

  const [payment, setPayment] = useState<Payment | null>(null);
  const [loaded, setLoaded] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [worker, setWorker] = useState<Profile | null>(null);

  const load = useCallback(async () => {
    setError(null);
    const { data, error: paymentError } = await fetchJobPayment(job.id);
    if (paymentError) setError(userMessage(paymentError));
    else setPayment(data);
    setLoaded(true);
  }, [job.id]);

  useFocusEffect(
    useCallback(() => {
      void load();
    }, [load])
  );

  useFocusEffect(
    useCallback(() => {
      let active = true;
      if (!job.assigned_worker_id) return;
      fetchProfileById(job.assigned_worker_id).then(({ data }) => {
        if (active) setWorker(data);
      });
      return () => {
        active = false;
      };
    }, [job.assigned_worker_id])
  );

  const workerName = worker?.full_name ?? 'your worker';
  // A2 (P8-14): a held payment whose refund is queued (the job was cancelled) confirms nothing.
  const confirmed = !!payment && isHeld(payment) && !isRefundQueued(payment);

  // Anything short of held: report the truth, never the celebration.
  if (!loaded || error || !confirmed) {
    const state: ScreenState = !loaded
      ? { kind: 'loading', variant: 'spinner' }
      : error
        ? { kind: 'error', message: error, onRetry: () => void load() }
        : payment && isRefundQueued(payment)
          ? {
              kind: 'empty',
              title: 'Not confirmed',
              body: 'A refund of this payment has started. The job page shows where it stands.',
              actionLabel: 'Back to the Job',
              onAction: goBackOrHome,
            }
          : {
              kind: 'empty',
              title: 'Not confirmed yet',
              body: payment
                ? 'The payment is authorized but not yet protected. Finish checkout to confirm the job.'
                : 'This job’s payment hasn’t been set up yet. Protect it in checkout to confirm the job.',
              actionLabel: 'Go to checkout',
              onAction: () => navigation.replace('Checkout', { job }),
            };
    return (
      <DetailScreen
        title="Job Confirmed"
        onBack={goBackOrHome}
        state={state}
        sections={[]}
      />
    );
  }

  return (
    <SuccessScreen
      title="Job Confirmed"
      icon="shield-checkmark"
      body={`${workerName} is hired and your payment is protected. Funds stay held until the work is done and approved — nothing has been released.`}
      details={
        <Card style={styles.details}>
          <View style={styles.workerRow}>
            <Avatar name={worker?.full_name} uri={worker?.avatar_url} size={48} />
            <View style={styles.workerCopy}>
              <Text style={styles.workerName} numberOfLines={1}>
                {worker?.full_name ?? 'Hired worker'}
              </Text>
              <Text style={styles.workerMeta} numberOfLines={2}>
                {job.title}
              </Text>
            </View>
          </View>

          {arrivalWindowLabel(job) ? (
            <View style={styles.scheduleRow}>
              <Text style={styles.scheduleLabel}>Scheduled</Text>
              <Text style={styles.scheduleValue}>{arrivalWindowLabel(job)}</Text>
            </View>
          ) : null}

          <View style={styles.paymentBlock}>
            {/* Tier A (C2, D-4): the customer's held figure is the row's own
                charge_amount_cents — what the card was charged. */}
            {/* C8: the caption under the figure says the state once — no pill
                beside it repeating "held in protection". */}
            <MoneyText
              cents={customerChargeCents(payment)}
              state={payment.status}
              size="lg"
              refundFailed={isRefundFailed(payment)}
              refundArranged={isRefundArranged(payment)}
            />
            {/* The money fact — the row reads held, which is the only state
                this screen renders over. */}
            <Text style={styles.paymentNote}>
              Your card was charged. Nothing reaches the worker until the finished work is approved.
            </Text>
          </View>
        </Card>
      }
      actions={[
        {
          label: 'View Job',
          onPress: () => navigation.popTo('ClientJobDetail', { job }),
        },
        {
          label: `Message ${worker?.full_name ?? 'worker'}`,
          variant: 'secondary',
          onPress: () => navigation.navigate('Chat', { jobId: job.id }),
        },
      ]}
    />
  );
}

const stylesFor = themedStyles((colors: ColorPalette) =>
  StyleSheet.create({
  // The lit Card (its own radius, rim, ground and padding), as on the posting flow's cards.
  details: {
    gap: spacing.md,
  },
  workerRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.md,
  },
  workerCopy: {
    flex: 1,
    minWidth: 0,
    gap: 2,
  },
  workerName: {
    ...textScale.headline,
    fontWeight: '800',
    color: colors.ink,
  },
  workerMeta: {
    ...textScale.label,
    fontWeight: '400',
    color: colors.textMuted,
  },
  scheduleRow: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    gap: spacing.md,
    paddingTop: spacing.sm,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  scheduleLabel: {
    ...textScale.label,
    fontWeight: '400',
    color: colors.textMuted,
  },
  scheduleValue: {
    flexShrink: 1,
    ...textScale.body,
    fontWeight: '700',
    color: colors.ink,
    textAlign: 'right',
  },
  paymentBlock: {
    gap: spacing.sm,
    paddingTop: spacing.sm,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  paymentNote: {
    ...textScale.footnote,
    fontWeight: '400',
    lineHeight: 17,
    color: colors.textMuted,
  },
  }),
);
