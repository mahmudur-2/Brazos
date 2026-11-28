import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { buildLine } from '../scripts/e2e-build.mjs';
import { STAGING_REF } from '../scripts/supabase-ref.mjs';

/**
 * The e2e iOS workflow: Maestro flows on a GitHub macOS runner against a simulator
 * app. It builds the app of this commit on the Mac itself (a local build, no
 * metered EAS build) unless the dispatch names an EAS build, never submits, never
 * reaches Supabase, and consumes only the secrets below. The run summary says
 * whether the app was made from this commit.
 */

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const workflow = readFileSync(join(root, '.github/workflows/e2e-ios.yml'), 'utf8');

// Executable YAML only: a comment that states a rule must not trip it.
const code = workflow
  .split(/\r?\n/)
  .filter((line) => !/^\s*#/.test(line))
  .map((line) => line.replace(/\s+#.*$/, ''))
  .join('\n');

test('e2e iOS runs on manual dispatch only', () => {
  assert.match(code, /^on:\n  workflow_dispatch:\n    inputs:\n      build_id:/m);
  // D-v3-10: macOS minutes are metered, so no push trigger of any kind.
  const on = code.match(/^on:\n([\s\S]*?)^permissions:/m);
  assert.ok(on, 'no on: block before permissions:');
  assert.doesNotMatch(on[1], /^  push:/m);
  assert.doesNotMatch(code, /^\s*(push|pull_request|pull_request_target|schedule|workflow_run):/m);
  assert.match(code, /runs-on: macos-15$/m);
});

test('e2e iOS installs Maestro from the pinned GitHub release, with retries', () => {
  assert.match(
    code,
    /curl [^\n]*--retry[^\n]*https:\/\/github\.com\/mobile-dev-inc\/maestro\/releases\/download\/cli-\$\{MAESTRO_VERSION\}\/maestro\.zip/
  );
  assert.doesNotMatch(workflow, /get\.maestro\.mobile\.dev/);
});

test('e2e iOS passes the run id to the flows', () => {
  assert.match(code, /^\s+MAESTRO_RUN_ID: \$\{\{ github\.run_id \}\}$/m);
});

test('e2e iOS pins every action to a full SHA with a version comment', () => {
  const uses = [...workflow.matchAll(/^\s*uses:\s*(.+)$/gm)].map((m) => m[1].trim());
  assert.ok(uses.length > 0, 'the workflow uses no actions at all — check the file');
  const unpinned = uses.filter((ref) => !/^[\w.-]+\/[\w.-]+@[0-9a-f]{40} # v\d/.test(ref));
  assert.deepEqual(unpinned, [], `unpinned action reference(s): ${unpinned.join(', ')}`);
});

test('e2e iOS reads only the Expo token, the four Maestro test-account secrets and the artifact key', () => {
  const names = [...new Set([...code.matchAll(/secrets\.(\w+)/g)].map((m) => m[1]))].sort();
  assert.deepEqual(names, [
    'ARTIFACT_KEY',
    'EXPO_TOKEN',
    'MAESTRO_E2E_OTP',
    'MAESTRO_E2E_OTP_2',
    'MAESTRO_E2E_PHONE',
    'MAESTRO_E2E_PHONE_2',
  ]);
  assert.match(code, /^permissions:\n  contents: read\n(?!  )/m, 'permissions must be contents: read only');
});

/** One job's block (two-space indent under jobs:), comments removed. */
const job = (name) => code.match(new RegExp(`^  ${name}:\\n((?: {4}.*\\n|[ \\t]*\\n)*)`, 'm'))?.[1] ?? '';

test('e2e iOS builds the app of this commit on the Mac (a local build, never a metered EAS build), only the e2e-test app, and never submits or reaches Supabase', () => {
  assert.doesNotMatch(code, /supabase\.co/i);
  // build:list and build:view only read; any other EAS build verb without --local is metered quota.
  const builds = [...code.matchAll(/\beas(?:-cli(?:@\S+)?)?\s+(?:build(?!:(?:list|view)\b)|workflow:run)[^\n]*/g)].map((m) => m[0]);
  assert.deepEqual(builds, ['eas-cli@27.7.0 build --local --platform ios --profile e2e-test --non-interactive --output "$archive"']);
  assert.doesNotMatch(code, /build_this_commit|ubuntu-latest/);
  assert.deepEqual([...code.matchAll(/^  (\w+):\n {4}name:/gm)].map((m) => m[1]), ['maestro'], 'one job');
  assert.doesNotMatch(code, /\bsubmit\b/);
});

test('e2e iOS tests the app it just built, or the EAS build the dispatch names, after checking its public values', () => {
  const maestro = job('maestro');
  assert.doesNotMatch(maestro, /^ {4}(needs|if):/m);
  assert.match(maestro, /^ {4}timeout-minutes: 240$/m);
  assert.match(maestro, /^ {10}BUILD_ID: \$\{\{ inputs\.build_id \}\}$/m);
  assert.match(maestro, /if \[ -n "\$BUILD_ID" \]; then\n(?:.*\n)*?\s+npx --yes eas-cli@27\.7\.0 build:view "\$BUILD_ID" --json > "\$meta"\n/);
  assert.match(maestro, /url=\$\(node scripts\/e2e-build\.mjs "\$meta"\)/);
  // The Xcode of Expo's sdk-54 cloud image, for the build step only.
  assert.match(maestro, /^ {10}DEVELOPER_DIR: \/Applications\/Xcode_26\.0\.1\.app\/Contents\/Developer$/m);
  const check = maestro.indexOf(`npx --yes eas-cli@27.7.0 env:exec preview 'node scripts/e2e-app-check.mjs "$APP_PATH"' --non-interactive`);
  assert.ok(check > 0, 'the app check runs in the preview environment');
  assert.ok(check < maestro.indexOf('xcrun simctl install booted'), 'the app is checked before it is installed');
});

// The repo is public, so the log is public: every non-public preview value is masked before the build can print it.
test("e2e iOS masks the preview environment's non-public values before the build, prints none, and removes the pulled file", () => {
  const maestro = job('maestro');
  const start = maestro.indexOf("- name: Mask the preview environment's non-public values in this log");
  assert.ok(start > 0, 'no mask step');
  assert.ok(start < maestro.indexOf('build --local'), 'the mask step runs before the build');
  const step = maestro.slice(start, maestro.indexOf('      - name: ', start + 1));
  assert.match(step, /^ {10}file="\$RUNNER_TEMP\/preview\.env"\n {10}trap 'rm -f "\$file"; rm -rf \.eas\/\.env' EXIT\n {10}npx --yes eas-cli@27\.7\.0 env:pull preview --path "\$file" --non-interactive\n {10}node scripts\/e2e-mask\.mjs "\$file"\n/m);
  assert.doesNotMatch(step, /\bset -x\b|\bcat\b|\becho\b|\bprintf\b|::add-mask::/, 'the step itself prints nothing');
});

test('e2e-mask.mjs masks every line of every value whose name is not EXPO_PUBLIC_, and prints nothing else', () => {
  const dir = mkdtempSync(join(tmpdir(), 'brazos-mask-'));
  const file = join(dir, 'preview.env');
  writeFileSync(
    file,
    [
      '# Environment: preview',
      '',
      'EXPO_PUBLIC_SUPABASE_URL=https://public.example',
      'SENTRY_AUTH_TOKEN=sntrys_abc',
      'PEM=-----BEGIN KEY-----',
      'QUJDREVGR0g=',
      '-----END KEY-----',
      'EMPTY=',
      '# ROBOT=***** (secret)',
    ].join('\n')
  );
  const run = spawnSync(process.execPath, [join(root, 'scripts/e2e-mask.mjs'), file], { encoding: 'utf8' });
  assert.equal(run.status, 0, run.stderr);
  const lines = run.stdout.trim().split('\n');
  assert.ok(lines.every((line) => line.startsWith('::add-mask::')), 'it prints only mask commands');
  const masked = lines.map((line) => line.slice('::add-mask::'.length));
  for (const value of ['sntrys_abc', '-----BEGIN KEY-----', 'QUJDREVGR0g=', '-----END KEY-----']) {
    assert.ok(masked.includes(value), `${value} is not masked`);
  }
  assert.ok(!run.stdout.includes('https://public.example'), 'an EXPO_PUBLIC_ value is public and stays readable');
  assert.ok(!masked.includes(''), 'no empty mask');
});

test('e2e-app-check.mjs passes only on a bundle with the staging values and a Stripe TEST key', () => {
  const dir = mkdtempSync(join(tmpdir(), 'brazos-app-'));
  const good = {
    EXPO_PUBLIC_SUPABASE_URL: `https://${STAGING_REF}.supabase.co`,
    EXPO_PUBLIC_SUPABASE_KEY: 'sb_publishable_abc123',
    EXPO_PUBLIC_STRIPE_PUBLISHABLE_KEY: 'pk_test_abc123',
  };
  const check = (values, bundle = Object.values(values).join(' ')) => {
    writeFileSync(join(dir, 'main.jsbundle'), bundle);
    return spawnSync(process.execPath, [join(root, 'scripts/e2e-app-check.mjs'), dir], {
      encoding: 'utf8',
      env: { PATH: process.env.PATH, ...values },
    });
  };
  const ok = check(good);
  assert.equal(ok.status, 0, ok.stdout + ok.stderr);
  for (const value of Object.values(good)) assert.ok(!ok.stdout.includes(value), 'a value is printed');
  assert.equal(check({ ...good, EXPO_PUBLIC_STRIPE_PUBLISHABLE_KEY: 'pk_live_abc123' }).status, 1);
  assert.equal(check({ ...good, EXPO_PUBLIC_SUPABASE_URL: 'https://aaaaaaaaaaaaaaaaaaaa.supabase.co' }).status, 1);
  assert.equal(check(good, 'nothing').status, 1);
  assert.equal(check(good, Object.values(good).join(' ') + ' sb_secret_x').status, 1);
});

const SHA = '0123456789abcdef0123456789abcdef01234567';
const OLD = 'fedcba9876543210fedcba9876543210fedcba98';

test('the summary line says whether the app under test was made from the commit this run tests', () => {
  assert.equal(
    buildLine({ id: 'b-1', gitCommitHash: SHA }, SHA),
    `App under test: EAS build b-1, made from commit ${SHA}. This run tests commit ${SHA}: the same commit, so this run is release evidence.`
  );
  assert.equal(
    buildLine({ id: 'b-1', gitCommitHash: OLD }, SHA),
    `App under test: EAS build b-1, made from commit ${OLD}. This run tests commit ${SHA}: NOT the same commit, so the flows test an older app: this run is compatibility evidence, not release evidence.`
  );
  // A short hash is not the commit: no guess.
  assert.match(buildLine({ id: 'b-1', gitCommitHash: SHA.slice(0, 7) }, SHA), /: NOT the same commit, /);
  for (const gitCommitHash of [undefined, null, '']) {
    assert.equal(
      buildLine({ id: 'b-1', gitCommitHash }, SHA),
      `App under test: EAS build b-1; EAS did not report the commit it was made from. This run tests commit ${SHA}; the two cannot be compared, so this run is compatibility evidence, not release evidence.`
    );
  }
  // F15: "release evidence" only for a build of this very commit.
  assert.doesNotMatch(buildLine({ id: 'b-1', gitCommitHash: SHA.slice(0, 7) }, SHA), /is release evidence/);
});

test('e2e-build.mjs prints the archive URL, writes the line to the run summary, and stops on an unfinished build', () => {
  const dir = mkdtempSync(join(tmpdir(), 'brazos-e2e-'));
  const summary = join(dir, 'summary');
  writeFileSync(summary, '');
  const build = { id: 'b-1', status: 'FINISHED', isForIosSimulator: true, gitCommitHash: SHA, artifacts: { applicationArchiveUrl: 'https://example.com/app.tar.gz' } };
  const runWith = (answer) => {
    const meta = join(dir, 'build.json');
    writeFileSync(meta, JSON.stringify(answer));
    return spawnSync(process.execPath, [join(root, 'scripts/e2e-build.mjs'), meta], {
      encoding: 'utf8',
      env: { PATH: process.env.PATH, GITHUB_SHA: SHA, GITHUB_STEP_SUMMARY: summary },
    });
  };
  const listed = runWith([build]);
  assert.equal(listed.status, 0, listed.stderr);
  assert.equal(listed.stdout, 'https://example.com/app.tar.gz\n');
  assert.equal(readFileSync(summary, 'utf8'), `${buildLine(build, SHA)}\n\n`);
  assert.equal(runWith({ ...build, status: 'ERRORED' }).status, 1);
  assert.equal(runWith([]).status, 1);
});

test('e2e iOS runs every flow and always keeps the results', () => {
  // Run 37: one maestro invocation per flow, so a dead driver or a red flow never hides the rest.
  assert.match(code, /for flow in \.maestro\/\[0-9\]\[0-9\]-\*\.yml; do/);
  assert.match(code, /maestro test "\$flow" /);
  assert.match(code, /\[ "\$rc" -eq 0 \] \|\| status=1/, 'a red flow must still fail the job');
  assert.doesNotMatch(code, /maestro test[^\n]*\|\|\s*true/, 'a failing flow must fail the job');
  assert.match(code, /- name: Upload results\n\s+if: always\(\)\n\s+uses: actions\/upload-artifact@/);
});

test('FLOW-R3b · e2e iOS uploads in plain only the probe pictures, for one day; every other upload is the encrypted bundle', () => {
  const uploads = [...code.matchAll(/uses: actions\/upload-artifact@\S+\n {8}with:\n((?: {10}.*\n)+)/g)].map((m) => m[1]);
  assert.deepEqual(uploads.map((w) => w.match(/^ {10}path: (.+)$/m)?.[1]), ['e2e-results.tar.gpg', '|']);
  const plain = uploads[1];
  // Each plain path ends in the pictures' own name, so no other file can match. Four places, because the folder of a
  // takeScreenshot file depends on Maestro's version: the run folder, the flows folder, the debug tree, ~/.maestro/tests.
  assert.deepEqual(
    plain.split('\n').filter((line) => /^ {12}\S/.test(line)).map((line) => line.trim()),
    ['probe-plain-*.png', '.maestro/**/probe-plain-*.png', 'e2e-debug/**/probe-plain-*.png', '~/.maestro/tests/**/probe-plain-*.png']
  );
  // Two of the four places lie under a dot folder, which the upload action skips unless it is told not to.
  assert.match(plain, /^ {10}include-hidden-files: true$/m);
  assert.match(plain, /^ {10}name: e2e-probe-plain$/m);
  assert.match(plain, /^ {10}if-no-files-found: ignore$/m);
  assert.match(plain, /^ {10}retention-days: 1$/m);
  // Directly after the encrypted upload, with the same pinned action, and it can never fail the job.
  const after = code.slice(code.indexOf('- name: Upload results') + 1);
  assert.match(after.slice(after.indexOf('- name: ')), /^- name: Upload the plain probe pictures\n {8}if: always\(\)\n {8}continue-on-error: true\n {8}uses: actions\/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02\n/);
});
