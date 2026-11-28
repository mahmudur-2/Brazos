import test from 'node:test';
import assert from 'node:assert/strict';
import { loadModule, read } from './loadModule.mjs';

/**
 * R2 (20261128080000_private_data.sql): "Remove Photo" removes the files of the person's own
 * avatars/<id>/ folder, not only the link on the profile (an older upload of another kind, say
 * avatar.png after avatar.jpg, is one more file there).
 */

globalThis.__DEV__ = false;

function storageWorld(listAnswer, removeAnswer = (paths) => ({ data: paths.map((name) => ({ name })), error: null })) {
  const world = { lists: [], removes: [] };
  world.client = {
    storage: {
      from: (bucket) => ({
        list: async (path) => {
          world.lists.push({ bucket, path });
          return listAnswer();
        },
        remove: async (paths) => {
          world.removes.push({ bucket, paths });
          return removeAnswer(paths);
        },
      }),
    },
  };
  return world;
}

async function storageFor(world) {
  return loadModule('lib/storage.ts', {
    './mediaMetadata': {},
    './supabase': { supabase: world.client },
    './uploadRules': { DELETE_UNFINISHED_MESSAGE: 'unfinished' },
  });
}

test('R2: removeAvatarFiles lists the person\'s own avatar folder and removes every file in it', async () => {
  const world = storageWorld(() => ({ data: [{ name: 'avatar.jpg' }, { name: 'avatar.png' }], error: null }));
  const storage = await storageFor(world);
  assert.deepEqual(await storage.removeAvatarFiles('u1'), { error: null });
  assert.deepEqual(world.lists, [{ bucket: 'avatars', path: 'u1' }]);
  assert.deepEqual(world.removes, [{ bucket: 'avatars', paths: ['u1/avatar.jpg', 'u1/avatar.png'] }]);
});

test('R2: an empty folder sends no removal; a failed list is an error', async () => {
  const empty = storageWorld(() => ({ data: [], error: null }));
  assert.deepEqual(await (await storageFor(empty)).removeAvatarFiles('u1'), { error: null });
  assert.deepEqual(empty.removes, []);
  const failed = storageWorld(() => ({ data: null, error: new Error('down') }));
  assert.equal((await (await storageFor(failed)).removeAvatarFiles('u1')).error?.message, 'down');
  assert.deepEqual(failed.removes, []);
});

test('S8 review: a removal that answers no error but removes fewer files than named is not done', async () => {
  const list = () => ({ data: [{ name: 'avatar.jpg' }, { name: 'avatar.png' }], error: null });
  for (const removeAnswer of [() => ({ data: [{ name: 'u1/avatar.jpg' }], error: null }), () => ({ data: null, error: null })]) {
    const world = storageWorld(list, removeAnswer);
    assert.equal((await (await storageFor(world)).removeAvatarFiles('u1')).error?.message, 'unfinished');
  }
});

test('[static] R2: "Remove Photo" removes the files once the profile no longer names the photo', () => {
  const screen = read('screens/ProfileScreen.tsx');
  const handler = screen.slice(screen.indexOf("await updateProfile({ avatar_url: null })"));
  assert.match(handler, /if \(data\) setProfile\(data\);\s*\/\/[^\n]*\n\s*void removeAvatarFiles\(user\.id\)\.then/);
});
