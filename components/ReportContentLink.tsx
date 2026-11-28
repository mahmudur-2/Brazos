import { useEffect, useState } from 'react';
import { Pressable, StyleSheet, Text, View, type StyleProp, type ViewStyle } from 'react-native';
import { Ionicons } from '@expo/vector-icons';
import { PressScale } from './PressScale';
import { PRESS_DIM } from './PressScale.shared';
import { ReportDialog } from './ReportDialog';
import { useAuth } from '../hooks/useAuth';
import { useHiddenUserIds } from '../hooks/useHiddenUserIds';
import { blockPerson, unblockPerson } from '../lib/blockActions';
import { personSafetyItems } from '../lib/chatMenus';
import { fetchRelation, type ReportSubject } from '../lib/moderation';
import { spacing, themedStyles, useThemeColors, type ColorPalette } from '../lib/theme';

type ReportContentLinkProps = {
  /** The job post, profile, review or portfolio photo being reported. */
  subject: ReportSubject;
  /** The person who wrote or owns it. Null while unknown: nothing renders. */
  reportedId: string | null | undefined;
  reportedName: string;
  jobId?: string | null;
  /** "Report" by default; "Report this job", "Report this review"… */
  label?: string;
  style?: StyleProp<ViewStyle>;
};

/**
 * FIX-RUN B3 (Apple guideline 1.2) — Report + Block wherever another person's
 * content is shown, not only in chat and the inbox. One quiet text link that
 * opens the shared ReportDialog (whose "Also block this person" is the block),
 * with the subject recorded on the report. Never on your own content, and
 * never signed out. The dialog mounts on first use, so a list of links costs
 * nothing until one is tapped.
 *
 * A6: beside it, the menus' own Block (or Unblock) row (lib/chatMenus.ts),
 * running the one Block (lib/blockActions.ts), so a person can block without
 * filing a report. Whether this viewer blocks them is the relation the chat
 * reads, asked only for a hidden person (a block either way hides).
 */
export function ReportContentLink({
  subject,
  reportedId,
  reportedName,
  jobId,
  label = 'Report',
  style,
}: ReportContentLinkProps) {
  const { user } = useAuth();
  const { palette: colors } = useThemeColors();
  const styles = stylesFor(colors);
  const [open, setOpen] = useState(false);
  const [mounted, setMounted] = useState(false);
  const hidden = useHiddenUserIds();
  const [blocking, setBlocking] = useState(false);

  useEffect(() => {
    if (!user || !reportedId || !hidden.has(reportedId)) {
      setBlocking(false);
      return;
    }
    let active = true;
    void fetchRelation(user.id, reportedId).then((relation) => {
      if (active) setBlocking(relation.blocking);
    });
    return () => {
      active = false;
    };
  }, [user, reportedId, hidden]);

  if (!user || !reportedId || reportedId === user.id) return null;

  const [blockRow] = personSafetyItems({
    blocking,
    onBlock: () => void blockPerson(user.id, reportedId, reportedName),
    onUnblock: () => void unblockPerson(user.id, reportedId),
    onReport: () => setOpen(true),
  });

  return (
    <View style={[styles.row, style]}>
      <Pressable
        accessibilityRole="button"
        accessibilityLabel={label}
        accessibilityHint={`Report or block ${reportedName}`}
        hitSlop={8}
        onPress={() => {
          setMounted(true);
          setOpen(true);
        }}
        style={({ pressed }) => [styles.link, pressed && styles.pressed]}
      >
        <Ionicons name="flag-outline" size={14} color={colors.textMuted} />
        <Text style={styles.text}>{label}</Text>
      </Pressable>
      <PressScale
        haptic={false}
        dim={PRESS_DIM}
        accessibilityRole="button"
        accessibilityLabel={`${blockRow.label} ${reportedName}`}
        hitSlop={8}
        onPress={blockRow.onPress}
        style={styles.link}
      >
        <Ionicons name={blockRow.icon} size={14} color={colors.textMuted} />
        <Text style={styles.text}>{blockRow.label}</Text>
      </PressScale>
      {mounted ? (
        <ReportDialog
          visible={open}
          reporterId={user.id}
          reportedId={reportedId}
          reportedName={reportedName}
          jobId={jobId ?? null}
          subject={subject}
          onClose={() => setOpen(false)}
        />
      ) : null}
    </View>
  );
}

const stylesFor = themedStyles((colors: ColorPalette) =>
  StyleSheet.create({
    row: {
      flexDirection: 'row',
      alignItems: 'center',
      alignSelf: 'flex-start',
      gap: spacing.lg,
    },
    link: {
      flexDirection: 'row',
      alignItems: 'center',
      gap: spacing.xs,
      minHeight: 44,
      paddingVertical: spacing.xs,
    },
    pressed: { opacity: 0.6 },
    text: {
      fontSize: 13,
      fontWeight: '600',
      color: colors.textMuted,
    },
  })
);
