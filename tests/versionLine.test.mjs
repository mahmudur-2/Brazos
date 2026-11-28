// Look order 2.5 (2026-11-28) — WHICH CODE THIS PHONE RUNS: the quiet line at the foot of the Profile hub
// names the app version and, when an over-the-air update is running, the first 8 characters of its id.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { versionLine } from '../lib/versionLine.ts';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (path) => readFileSync(join(root, path), 'utf8');

test('[executed] the version line: the version alone with no update id, the update id\'s first 8 characters with one', () => {
  assert.equal(versionLine('1.0.0', null), 'Version 1.0.0');
  assert.equal(versionLine('1.0.0', '1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d'), 'Version 1.0.0 · Update 1a2b3c4d');
});

test('[static] the id comes from expo-updates through a caught require, and the Profile hub shows the line in the footnote style', () => {
  const lib = read('lib/versionLine.ts');
  assert.match(lib, /try \{\s*return require\('expo-updates'\) as UpdatesModule;\s*\} catch \{\s*return null;\s*\}/);
  const profile = read('screens/ProfileScreen.tsx');
  assert.match(profile, /const VERSION_LINE = appVersion \? versionLine\(appVersion, runningUpdateId\(\)\) : null;/);
  assert.match(profile, /\{VERSION_LINE \? <Text style=\{styles\.versionLine\}>\{VERSION_LINE\}<\/Text> : null\}/);
  assert.match(profile, /versionLine: \{\s*\.\.\.textScale\.footnote,\s*color: colors\.textSubtle,\s*textAlign: 'center',\s*\}/);
});
