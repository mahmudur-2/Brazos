import { alertAsync, confirmAsync } from './dialog';
import { userMessage } from './errorMessage';
import { blockUser, unblockUser } from './moderation';

/**
 * A6 (Apple 1.2) — THE ONE BLOCK, run by the chat header, the inbox row and the
 * link beside every Report. Confirms, blocks, names a failure. True once the
 * person said Block (blocked or not), so the caller reads the state again.
 */
export async function blockPerson(userId: string, otherId: string, name: string): Promise<boolean> {
  const ok = await confirmAsync({
    title: `Block ${name}?`,
    message: "You won't be able to message each other on any job. You can undo this later.",
    confirmText: 'Block',
    destructive: true,
  });
  if (!ok) return false;
  const { error } = await blockUser(userId, otherId);
  if (error) await alertAsync('Could not block', userMessage(error));
  return true;
}

/** The one Unblock: no confirm, a failure named. */
export async function unblockPerson(userId: string, otherId: string): Promise<void> {
  const { error } = await unblockUser(userId, otherId);
  if (error) await alertAsync('Could not unblock', userMessage(error));
}
