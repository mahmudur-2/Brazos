import test from 'node:test';
import assert from 'node:assert/strict';
import { read } from './loadModule.mjs';

/**
 * R4b (20261128080000_private_data.sql): send-push asks the database again, right before each Expo
 * request, which of the claimed phones are still the recipient's and on, and sends only to those.
 * The database half (push_targets_current) is supabase/tests/512_private_data.sql section 5.
 */

const source = read('supabase/functions/send-push/index.ts').replace(/\r\n/g, '\n');

test('[static] R4b: every Expo request sends only the pairs push_targets_current still confirms', () => {
  const loop = source.indexOf('for (const claimed of chunk(pairs, EXPO_MAX_BATCH)) {');
  assert.ok(loop > -1, 'the batches are the claimed pairs');
  const recheck = source.indexOf('const live = await stillBound(claimed);', loop);
  const filtered = source.indexOf('const batch = claimed.filter((p) => live.has(pairKey(p.row.recipient_id, p.token)));', loop);
  const send = source.indexOf('await fetch(EXPO_PUSH_URL', loop);
  assert.ok(recheck > loop && filtered > recheck && send > filtered, 'ask, filter, then send');
  assert.match(source, /rpc\('push_targets_current', \{\s*p_pairs: pairs\.map\(\(p\) => \(\{ recipient_id: p\.row\.recipient_id, token: p\.token \}\)\),\s*\}\)/);
  // No answer sends nothing: the rows stay pending and the next claim reads the phones again.
  assert.match(source, /if \(live === null\) \{\s*for \(const p of claimed\) errByRow\.set\(p\.row\.outbox_id, 'push_targets_current failed'\);\s*continue;\s*\}/);
});
