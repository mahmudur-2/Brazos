import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

// ---------------------------------------------------------------------------
// FIX-RUN B3 (2026-10-03) — Apple guideline 1.2, user-generated content.
//
// Report + Block wherever another person's content is shown (not only chat and
// the inbox); an "Inappropriate content" reason; the reported subject recorded;
// a blocked person's posts, profiles and reviews out of the viewer's feeds; a
// word filter enforced by the database (supabase/tests/280_content_filter.sql
// proves that half); and the inbox's Support pill reaching a real contact.
// ---------------------------------------------------------------------------

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (path) => readFileSync(join(root, path), 'utf8').replace(/\r\n/g, '\n');
const stripComments = (s) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '');

const MIGRATION = 'supabase/migrations/20261003000700_ugc_moderation.sql';

test('B3 · the reasons and subject kinds are the database allow-lists, exactly', () => {
  const moderation = read('lib/moderation.ts');
  const sql = read(MIGRATION);

  const reasons = [...moderation.slice(moderation.indexOf('export const REPORT_REASONS'), moderation.indexOf('] as const;')).matchAll(/value: '([a-z_]+)'/g)].map((m) => m[1]);
  const dbReasons = [...sql.match(/reports_reason_valid\s+check \(reason = any \(array\[([^\]]+)\]/)[1].matchAll(/'([a-z_]+)'/g)].map((m) => m[1]);
  assert.deepEqual([...reasons].sort(), [...dbReasons].sort());
  assert.ok(reasons.includes('inappropriate'));
  assert.match(moderation, /\{ value: 'inappropriate', label: 'Inappropriate content' \}/);

  const kinds = [...moderation.match(/REPORT_SUBJECT_KINDS = \[([^\]]+)\]/)[1].matchAll(/'([a-z_]+)'/g)].map((m) => m[1]);
  const dbKinds = [...sql.match(/subject_kind = any \(array\[([^\]]+)\]/)[1].matchAll(/'([a-z_]+)'/g)].map((m) => m[1]);
  assert.deepEqual(kinds, dbKinds);
});

test('B3 · a report carries its subject only when it has one; the dialog passes it through', () => {
  const moderation = stripComments(read('lib/moderation.ts'));
  assert.match(
    moderation,
    /\.\.\.\(params\.subject \? \{ subject_kind: params\.subject\.kind, subject_id: params\.subject\.id \} : \{\}\)/
  );
  const dialog = stripComments(read('components/ReportDialog.tsx'));
  assert.match(dialog, /subject\?: ReportSubject \| null;/);
  assert.match(dialog, /description,\s*subject,\s*\}\);/);
});

test('B3 · every surface that shows another person\'s content offers Report (and, through it, Block)', () => {
  const link = stripComments(read('components/ReportContentLink.tsx'));
  // Never on your own content, never signed out; the shared dialog does the rest.
  assert.match(link, /if \(!user \|\| !reportedId \|\| reportedId === user\.id\) return null;/);
  assert.match(link, /<ReportDialog[\s\S]*subject=\{subject\}/);

  const hosts = [
    ['screens/JobDetailScreen.tsx', "kind: 'job'"],
    ['components/MarketJobPreview.tsx', "kind: 'job'"],
    ['screens/WorkerProfileScreen.tsx', "kind: 'profile'"],
    ['screens/ProfileReviewsScreen.tsx', "kind: 'review'"],
  ];
  for (const [path, kind] of hosts) {
    const code = stripComments(read(path));
    assert.match(code, /import \{ ReportContentLink \} from '\.\.?\/(components\/)?ReportContentLink';/, `${path} imports the link`);
    assert.ok(code.includes('<ReportContentLink'), `${path} renders it`);
    assert.ok(code.includes(kind), `${path} reports a ${kind}`);
  }

  // (Lean D5 deleted the portfolio, PastWork's portfolio_item report with it, and with it the last
  // host of PhotoViewer's Report button; A5 removed the button.)
});

test('A6 · wherever a person can be reported they can be blocked, through the one Block the chat and the inbox run', () => {
  // The one action: the confirm's words, the block, the failure, the undo.
  const actions = stripComments(read('lib/blockActions.ts'));
  assert.match(
    actions,
    /title: `Block \$\{name\}\?`,\s*message: "You won't be able to message each other on any job\. You can undo this later\.",\s*confirmText: 'Block',\s*destructive: true,/
  );
  assert.match(actions, /const \{ error \} = await blockUser\(userId, otherId\);\s*if \(error\) await alertAsync\('Could not block', userMessage\(error\)\);/);
  assert.match(actions, /const \{ error \} = await unblockUser\(userId, otherId\);\s*if \(error\) await alertAsync\('Could not unblock', userMessage\(error\)\);/);

  // Chat and the inbox run it and keep no copy of their own.
  for (const path of ['screens/ChatScreen.tsx', 'screens/MessagesInboxScreen.tsx']) {
    const code = stripComments(read(path));
    assert.match(code, /import \{ blockPerson, unblockPerson \} from '\.\.\/lib\/blockActions';/, `${path} imports the one Block`);
    assert.doesNotMatch(code, /You won't be able to message each other/, `${path} keeps no copy of the confirm`);
  }

  // Beside every Report link (the four hosts above): the menus' own Block row, the same action.
  const link = stripComments(read('components/ReportContentLink.tsx'));
  assert.match(link, /const \[blockRow\] = personSafetyItems\(\{\s*blocking,/);
  assert.match(link, /onBlock: \(\) => void blockPerson\(user\.id, reportedId, reportedName\),/);
  assert.match(link, /onUnblock: \(\) => void unblockPerson\(user\.id, reportedId\),/);
  assert.match(link, /<PressScale[\s\S]*?dim=\{PRESS_DIM\}[\s\S]*?onPress=\{blockRow\.onPress\}[\s\S]*?\{blockRow\.label\}<\/Text>/);
  // The Report link beside it dims through the same shared press, never a local opacity.
  assert.match(link, /<PressScale\s+haptic=\{false\}\s+dim=\{PRESS_DIM\}\s+accessibilityRole="button"\s+accessibilityLabel=\{label\}/);
  assert.doesNotMatch(link, /<Pressable\b|opacity: 0\.6/);
  // Its state is the chat's: the relation, read again whenever the hidden set changes.
  assert.match(link, /fetchRelation\(user\.id, reportedId\)\.then\(\(relation\) => \{\s*if \(active\) setBlocking\(relation\.blocking\);/);
});

test('A7 · a person can always see whom they blocked and unblock them, from Account & Safety', () => {
  // The row sits inside the Account & Safety drop-down and opens its screen, as its neighbours do.
  const profile = stripComments(read('screens/ProfileScreen.tsx'));
  const panel = profile.slice(profile.indexOf('<DropdownBody open={safetyOpen}>'), profile.indexOf('</DropdownBody>', profile.indexOf('<DropdownBody open={safetyOpen}>')));
  assert.match(panel, /<PressScale[\s\S]*?dim=\{PRESS_DIM\}[\s\S]*?onPress=\{\(\) => navigation\.navigate\('BlockedPeople'\)\}[\s\S]*?accessibilityLabel="Blocked People"[\s\S]*?>Blocked People<\/Text>/);

  // One route, on the shared profile stack.
  assert.equal((read('lib/navigation.ts').match(/BlockedPeople: undefined;/g) ?? []).length, 1);
  const stacks = read('navigation/sharedStacks.tsx');
  assert.match(stacks, /import \{ BlockedPeopleScreen \} from '\.\.\/screens\/BlockedPeopleScreen';/);
  assert.match(stacks, /<ProfileStack\.Screen name="BlockedPeople" component=\{BlockedPeopleScreen\} \/>/);

  // The list: this person's own blocks (blocks_select_involved), the public names the inbox reads,
  // the one Unblock, then a fresh read; an empty list says so.
  const screen = stripComments(read('screens/BlockedPeopleScreen.tsx'));
  assert.match(screen, /<ScreenHeader title="Blocked People" onBack=\{goBackOrHome\} \/>/);
  assert.match(screen, /const lists = await fetchMyModerationLists\(user\.id\);/);
  assert.match(screen, /await fetchProfilesByIds\(\[\.\.\.lists\.blocking\]\)/);
  assert.match(screen, /await unblockPerson\(user\.id, person\.id\);\s*await load\(\);/);
  assert.match(screen, /title="Unblock"/);
  assert.match(screen, /<EmptyState[\s\S]*?title="No Blocked People"[\s\S]*?body="People you block appear here\."/);
});

test('B3 · a blocked person leaves the feeds: open jobs, worker search, reviews', () => {
  const hook = stripComments(read('hooks/useHiddenUserIds.ts'));
  assert.match(hook, /useSyncExternalStore\(subscribeHiddenUsers, hiddenUserIds, hiddenUserIds\)/);

  const moderation = stripComments(read('lib/moderation.ts'));
  // A block either way hides, and a new block hides at once.
  assert.match(moderation, /setHidden\(new Set\(\[\.\.\.blocking, \.\.\.blockedBy\]\)\);/);
  assert.match(moderation, /if \(!error\) hideUser\(otherId\);/);

  assert.match(stripComments(read('hooks/useOpenJobs.ts')), /jobs\.filter\(\(job\) => !hidden\.has\(job\.client_id\)\)/);
  assert.match(stripComments(read('screens/WorkerSearchScreen.tsx')), /searched\.matches\.filter\(\(match\) => !hidden\.has\(match\.profile\.id\)\)/);
  const reviews = stripComments(read('screens/ProfileReviewsScreen.tsx'));
  assert.match(reviews, /reviews\.filter\(\(review\) => !hidden\.has\(review\.reviewer_id\)\)/);
  assert.match(reviews, /data=\{visibleReviews\}/);
});

test('B3 · the inbox Support pill reaches the team through the published address', async () => {
  const filters = stripComments(read('lib/inboxFilters.ts'));
  assert.match(filters, /title: 'Talk to the Brazos team',\s*body: 'Email us and Brazos will reply within 2 business days\.',\s*action: 'Contact support',/);
  assert.doesNotMatch(filters, /coming soon/i);

  const inbox = stripComments(read('screens/MessagesInboxScreen.tsx'));
  // T5: the app's one opener (lib/appLinks.ts openSupportMail, run on both paths in
  // tests/supportContact.test.mjs); the inbox keeps no copy.
  assert.match(inbox, /import \{ openSupportMail \} from '\.\.\/lib\/appLinks';/);
  assert.doesNotMatch(inbox, /function openSupportMail|Linking/);
  assert.match(inbox, /onPress=\{\(\) => void openSupportMail\(\)\}/);
});

test('B3 · the word filter is the server\'s, with a plain refusal and no client copy of the list', () => {
  const sql = read(MIGRATION);
  assert.match(sql, /raise exception 'That includes words Brazos doesn''t allow\. Edit it and try again\.'/);
  assert.match(sql, /revoke all on function public\.reject_blocked_terms\(\) from public, anon, authenticated;/);
  assert.match(sql, /revoke all on table public\.blocked_terms from public, anon, authenticated;/);
  for (const [table, cols] of [
    ['jobs', "'title', 'description'"],
    ['profiles', "'bio'"],
    ['reviews', "'comment'"],
    ['messages', "'content'"],
    ['job_offers', "'message'"],
    ['portfolio_items', "'caption'"],
  ]) {
    assert.ok(
      sql.includes(`on public.${table}\n  for each row execute function public.reject_blocked_terms(${cols});`),
      `${table} is guarded on ${cols}`
    );
  }
  // The refusal reads as written wherever it surfaces.
  const em = read('lib/errorMessage.ts');
  assert.match(em, /lower\.includes\('blocked_content'\)/);
});
