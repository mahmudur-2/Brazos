import test from 'node:test';
import assert from 'node:assert/strict';
import { loadModule } from './loadModule.mjs';

/**
 * A3 — what the phone shows belongs to the person signed in NOW. The two shared stores
 * (hooks/useProfile.ts, hooks/useWorkerSkills.ts) run here as written, with React's hooks reduced to
 * plain calls: an answer that lands after the signed-in person changed is never shown.
 */

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const settle = async () => {
  for (let i = 0; i < 5; i += 1) await tick();
};
const react = (seen) => ({
  useCallback: (fn) => fn,
  useEffect: (fn) => fn(),
  useMemo: (fn) => fn(),
  useSyncExternalStore: (_subscribe, getSnapshot) => {
    const snap = getSnapshot();
    if (seen) seen.push(snap);
    return snap;
  },
});

test('a profile row of the person who left is never shown to the person signed in now', async () => {
  let user = { id: 'B' };
  const profiles = await loadModule('hooks/useProfile.ts', {
    react: react(),
    '../lib/errorMessage': { userMessage: (e) => String(e) },
    // get_my_profile() reads the signed-in person on the server (auth.uid()), so the stub reads `user`.
    '../lib/profiles': { fetchMyProfile: async () => ({ data: { id: user.id, full_name: `Person ${user.id}` }, error: null }) },
    './useAuth': { useAuth: () => ({ user }) },
  });
  const { setProfile } = profiles.useProfile();
  await settle();
  assert.equal(profiles.useProfile().profile.id, 'B');
  await settle();

  // A save made by A before signing out comes back now: it is not B's, so it is not shown.
  setProfile({ id: 'A', full_name: 'Person A' });
  assert.equal(profiles.useProfile().profile.id, 'B');
  await settle();

  // B's own save is shown at once.
  setProfile({ id: 'B', full_name: 'Person B, renamed' });
  assert.equal(profiles.useProfile().profile.full_name, 'Person B, renamed');
  await settle();
});

test('a services answer for the person who left is never shown to the person signed in now', async () => {
  let user = { id: 'A' };
  const answers = {};
  const seen = [];
  const skills = await loadModule('hooks/useWorkerSkills.ts', {
    react: react(seen),
    '../lib/jobs': { JOB_CATEGORIES: ['cleaning', 'moving'] },
    '../lib/services': {
      fetchWorkerServices: (id) => new Promise((resolve) => (answers[id] = resolve)),
    },
    '../lib/skillCategories': { SKILL_CATEGORIES: [] },
    '../lib/workerSkills': { deriveWorkerSkillKeys: () => new Set(), deriveWorkerSkillsState: () => 'ok' },
    './useAuth': { useAuth: () => ({ user }) },
    './useProfile': { useProfile: () => ({ profile: null, loading: false, error: null }) },
  });
  skills.useWorkerSkills(); // A's read starts
  user = { id: 'B' };
  skills.useWorkerSkills(); // A signed out, B signed in: B's read starts
  answers.B({ data: [], error: null });
  await settle();
  answers.A({ data: [{ category: 'cleaning' }], error: null }); // A's answer lands late
  await settle();
  skills.useWorkerSkills();
  const now = seen.at(-1);
  assert.equal(now.userId, 'B');
  assert.deepEqual(now.categories, []);
});
