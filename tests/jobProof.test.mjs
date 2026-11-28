import test from 'node:test';
import assert from 'node:assert/strict';
import { loadModule, read } from './loadModule.mjs';
import { jpegWithPlace, movieWithPlace } from './mediaFixtures.mjs';

/**
 * R1 (20261128080000_private_data.sql): the proof of a finished job (the worker's completion photos
 * and video) goes to the private bucket job-proof as a storage:// reference, and every place that
 * shows one signs it first, as chat photos are signed. Old public links still show as they are.
 */

globalThis.__DEV__ = false;
const rules = await loadModule('lib/uploadRules.ts', {});
const media = await loadModule('lib/mediaMetadata.ts', {});

function storageWorld() {
  const world = { uploads: [], removes: [], signs: [], files: new Map() };
  world.client = {
    storage: {
      from: (bucket) => ({
        upload: async (path, body, options) => {
          world.uploads.push({ bucket, path, options });
          return { error: null };
        },
        getPublicUrl: (path) => ({ data: { publicUrl: `https://x.supabase.co/storage/v1/object/public/${bucket}/${path}` } }),
        remove: async (paths) => {
          world.removes.push({ bucket, paths });
          return { data: paths.map((name) => ({ name })), error: null };
        },
        createSignedUrl: async (path, ttl) => {
          world.signs.push({ bucket, path, ttl });
          return { data: { signedUrl: `https://x.supabase.co/storage/v1/object/sign/${bucket}/${path}?token=t` }, error: null };
        },
      }),
    },
  };
  globalThis.fetch = async (uri) => {
    const bytes = world.files.get(uri);
    return { arrayBuffer: async () => bytes.slice().buffer };
  };
  return world;
}

async function storageFor(world) {
  return loadModule('lib/storage.ts', {
    './mediaMetadata': media,
    './supabase': { supabase: world.client },
    './uploadRules': rules,
  });
}

test('R1: a completion photo and a completion video go to job-proof and come back as storage:// references', async () => {
  const world = storageWorld();
  const storage = await storageFor(world);
  world.files.set('file:///done.jpg', jpegWithPlace().bytes);
  world.files.set('file:///done.mov', movieWithPlace().bytes);

  const photo = await storage.uploadJobPhoto('job1', { uri: 'file:///done.jpg' });
  assert.equal(photo.error, null);
  assert.equal(world.uploads[0].bucket, 'job-proof');
  assert.match(world.uploads[0].path, /^job1\/\d+-[a-z0-9]+\.jpg$/);
  assert.equal(photo.url, `storage://job-proof/${world.uploads[0].path}`);

  const video = await storage.uploadCompletionVideo('job1', { uri: 'file:///done.mov' });
  assert.equal(video.error, null);
  assert.equal(world.uploads[1].bucket, 'job-proof');
  assert.match(world.uploads[1].path, /^job1\/completion\/\d+-[a-z0-9]+\.mov$/);
  assert.equal(video.url, `storage://job-proof/${world.uploads[1].path}`);
});

test('R1: deleteJobPhoto removes a job-proof reference from job-proof, an old public link from job-photos', async () => {
  const world = storageWorld();
  const storage = await storageFor(world);
  assert.deepEqual(await storage.deleteJobPhoto('storage://job-proof/job1/a.jpg'), { error: null });
  assert.deepEqual(world.removes[0], { bucket: 'job-proof', paths: ['job1/a.jpg'] });
  assert.deepEqual(await storage.deleteJobPhoto('https://x.supabase.co/storage/v1/object/public/job-photos/job1/b.jpg'), { error: null });
  assert.deepEqual(world.removes[1], { bucket: 'job-photos', paths: ['job1/b.jpg'] });
});

test('R1: a job-proof reference is signed with the chat link lifetime; anything else is not one', async () => {
  const world = storageWorld();
  const storage = await storageFor(world);
  assert.equal(storage.isJobProofReference('storage://job-proof/job1/a.jpg'), true);
  assert.equal(storage.isJobProofReference('https://x.supabase.co/storage/v1/object/public/job-photos/job1/a.jpg'), false);
  assert.equal(storage.isJobProofReference('storage://chat-photos/job1/u1/1.jpg'), false);
  assert.equal(storage.isJobProofReference(null), false);
  const url = await storage.resolveChatMediaUrl('job-proof', 'storage://job-proof/job1/a.jpg');
  assert.equal(url, 'https://x.supabase.co/storage/v1/object/sign/job-proof/job1/a.jpg?token=t');
  assert.deepEqual(world.signs, [{ bucket: 'job-proof', path: 'job1/a.jpg', ttl: 6 * 60 * 60 }]);
});

test('[static] R1: the photo, the full-screen viewer and the video sign a job-proof reference before showing it', () => {
  const hook = read('hooks/useProofUri.ts');
  assert.match(hook, /isJobProofReference\(uri\)/);
  assert.match(hook, /resolveChatMediaUrl\('job-proof', uri\)/);
  assert.match(read('components/RemoteImage.tsx'), /const uri = useProofUri\(givenUri\);/);
  assert.match(read('components/PhotoViewer.tsx'), /const uri = useProofUri\(givenUri\);/);
  assert.match(read('components/JobVideo.tsx'), /useVideoPlayer\(useProofUri\(uri\),/);
});

test('S8 review: a link signed for the person who signed out, answered after the device forgot its links, is neither kept nor shown', async () => {
  const world = storageWorld();
  const answers = [];
  const later = () => new Promise((resolve) => answers.push(resolve));
  const signing = world.client.storage.from;
  world.client.storage.from = (bucket) => ({
    ...signing(bucket),
    createSignedUrl: async (path) => { world.signs.push({ path }); await later(); return { data: { signedUrl: `https://s/${path}?token=old` }, error: null }; },
    createSignedUrls: async (paths) => { world.signs.push({ paths }); await later(); return { data: paths.map((path) => ({ path, signedUrl: `https://s/${path}?token=old`, error: null })), error: null }; },
  });
  const storage = await storageFor(world);
  const one = storage.resolveChatMediaUrl('job-proof', 'storage://job-proof/job1/a.jpg');
  const many = storage.resolveChatMediaUrls('job-proof', ['storage://job-proof/job1/b.jpg']);
  await new Promise((resolve) => setImmediate(resolve));
  storage.clearSignedUrls();
  answers.forEach((answer) => answer());
  assert.equal(await one, null);
  assert.deepEqual(await many, [null]);
  // Nothing was kept: the next person's view signs again.
  const again = storage.resolveChatMediaUrl('job-proof', 'storage://job-proof/job1/a.jpg');
  await new Promise((resolve) => setImmediate(resolve));
  answers.at(-1)();
  assert.equal(await again, 'https://s/job1/a.jpg?token=old');
  assert.equal(world.signs.length, 3);
});

test('S8 review: a stored value whose path climbs out of its folder is never signed nor removed, and a broken link is nothing to delete', async () => {
  const world = storageWorld();
  const storage = await storageFor(world);
  for (const value of ['storage://job-proof/job1/../job2/a.jpg', 'storage://job-proof/job1/./a.jpg', 'storage://job-proof//a.jpg',
    'https://x.supabase.co/storage/v1/object/public/job-proof/job1/%2E%2E/job2/a.jpg']) {
    assert.equal(await storage.resolveChatMediaUrl('job-proof', value), null, value);
  }
  assert.deepEqual(await storage.resolveChatMediaUrls('job-proof', ['storage://job-proof/job1/../job2/a.jpg']), [null]);
  assert.deepEqual(world.signs, []);
  assert.equal((await storage.deleteJobPhoto('storage://job-proof/job1/../job2/a.jpg')).error?.message, rules.DELETE_UNFINISHED_MESSAGE);
  assert.deepEqual(await storage.deleteJobPhoto('https://x.supabase.co/storage/v1/object/public/job-photos/job1/%E0%A4%A.jpg'), { error: null });
  assert.deepEqual(world.removes, []);
});
