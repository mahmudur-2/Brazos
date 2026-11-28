import { useCallback, useRef, useState } from 'react';
import { FlatList, StyleSheet, Text } from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';
import { useFocusEffect } from '@react-navigation/native';
import { Avatar } from '../components/Avatar';
import { Button } from '../components/Button';
import { Card } from '../components/Card';
import { ScreenHeader } from '../components/ScreenHeader';
import { useAuth } from '../hooks/useAuth';
import { unblockPerson } from '../lib/blockActions';
import { userMessage } from '../lib/errorMessage';
import { fetchMyModerationLists } from '../lib/moderation';
import { goBackOrHome } from '../lib/navigationRef';
import { fetchProfilesByIds } from '../lib/profiles';
import { spacing, textScale, themedStyles, useThemeColors, type ColorPalette, screenGround } from '../lib/theme';
import { EmptyState, useScrollClearance } from '../ui/primitives';
import { SPINNER_STATE, ScreenStateView } from '../ui/templates/ScreenStates';

type BlockedPerson = { id: string; name: string | null; avatarUrl: string | null };

/**
 * A7 (Apple 1.2) — whom this account blocked, each with the one Unblock
 * (lib/blockActions.ts), so the block confirm's "You can undo this later." is
 * true for a person met only on a review or a job. Reached from the Account &
 * Safety drop-down on Profile; laid out as AdminReports, the panel's other list.
 */
export function BlockedPeopleScreen() {
  const { palette: colors, isDark } = useThemeColors();
  const styles = stylesFor(colors);
  const navClearance = useScrollClearance();
  const { user } = useAuth();
  const [people, setPeople] = useState<BlockedPerson[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [unblockingId, setUnblockingId] = useState<string | null>(null);
  // As AdminReports: only the most recently started read may land.
  const requestIdRef = useRef(0);

  const load = useCallback(async () => {
    if (!user) return;
    const requestId = ++requestIdRef.current;
    setError(null);
    const lists = await fetchMyModerationLists(user.id);
    const profiles = lists.error ? null : await fetchProfilesByIds([...lists.blocking]);
    if (requestId !== requestIdRef.current) return;
    if (lists.error) setError(userMessage(lists.error));
    else {
      // A profile the server no longer shows (a suspended account) still has its row: the block is real.
      const byId = new Map((profiles?.data ?? []).map((p) => [p.id, p]));
      setPeople(
        [...lists.blocking].map((id) => ({
          id,
          name: byId.get(id)?.full_name ?? null,
          avatarUrl: byId.get(id)?.avatar_url ?? null,
        })),
      );
    }
    setLoading(false);
  }, [user]);

  useFocusEffect(
    useCallback(() => {
      void load();
    }, [load]),
  );

  async function unblock(person: BlockedPerson) {
    if (!user) return;
    setUnblockingId(person.id);
    await unblockPerson(user.id, person.id);
    await load();
    setUnblockingId(null);
  }

  return (
    <SafeAreaView style={[styles.safe, screenGround(colors, isDark)]} edges={['top']}>
      <ScreenHeader title="Blocked People" onBack={goBackOrHome} />

      {error ? <Text style={styles.error}>{error}</Text> : null}

      {loading ? (
        <ScreenStateView state={SPINNER_STATE} />
      ) : (
        <FlatList
          data={people}
          keyExtractor={(item) => item.id}
          contentContainerStyle={[
            people.length === 0 ? styles.emptyContainer : styles.listContent,
            { paddingBottom: navClearance },
          ]}
          showsVerticalScrollIndicator={false}
          renderItem={({ item }) => (
            <Card style={styles.row}>
              <Avatar name={item.name} uri={item.avatarUrl} size={44} />
              <Text style={styles.name} numberOfLines={1}>
                {item.name ?? 'Someone'}
              </Text>
              <Button
                title="Unblock"
                variant="secondary"
                size="sm"
                onPress={() => void unblock(item)}
                loading={unblockingId === item.id}
              />
            </Card>
          )}
          ListEmptyComponent={
            <EmptyState icon="ban-outline" title="No Blocked People" body="People you block appear here." />
          }
        />
      )}
    </SafeAreaView>
  );
}

const stylesFor = themedStyles((colors: ColorPalette) =>
  StyleSheet.create({
    safe: {
      flex: 1,
      backgroundColor: colors.background,
    },
    listContent: {
      padding: spacing.lg,
      gap: spacing.md,
    },
    emptyContainer: {
      flexGrow: 1,
      justifyContent: 'center',
      padding: spacing.xl,
    },
    row: {
      flexDirection: 'row',
      alignItems: 'center',
      gap: spacing.md,
    },
    name: {
      flex: 1,
      ...textScale.headline,
      color: colors.text,
    },
    error: {
      color: colors.danger,
      backgroundColor: colors.dangerBg,
      paddingHorizontal: spacing.lg,
      paddingVertical: spacing.md,
      ...textScale.body,
    },
  }),
);
