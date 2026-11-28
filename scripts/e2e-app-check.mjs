#!/usr/bin/env node
/**
 * The e2e iOS workflow's check of the app under test (.github/workflows/e2e-ios.yml), tested in
 * tests/e2eWorkflow.test.mjs. Run it inside the "preview" environment, so the public app values are
 * in process.env:
 *
 *   eas env:exec preview 'node scripts/e2e-app-check.mjs "<path to the .app>"'
 *
 * Passes only when the app's bundle holds the staging Supabase URL and key and a Stripe TEST key,
 * and no live or secret key text. Prints fixed words and ok/BAD only, never a value.
 */
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { STAGING_REF, refFromRestUrl } from './supabase-ref.mjs';

const bundle = readFileSync(join(process.argv[2], 'main.jsbundle'));
const has = (s) => s !== '' && (bundle.includes(Buffer.from(s, 'utf8')) || bundle.includes(Buffer.from(s, 'utf16le')));
const url = process.env.EXPO_PUBLIC_SUPABASE_URL ?? '';
const key = process.env.EXPO_PUBLIC_SUPABASE_KEY ?? '';
const stripe = process.env.EXPO_PUBLIC_STRIPE_PUBLISHABLE_KEY ?? '';

const checks = [
  ['the Supabase URL is the staging project', refFromRestUrl(url) === STAGING_REF],
  ['the bundle holds the Supabase URL', has(url)],
  ['the bundle holds the Supabase key', has(key)],
  ['the Stripe key is a TEST key (pk_test_)', stripe.startsWith('pk_test_')],
  ['the bundle holds the Stripe key', has(stripe)],
  ...['pk_live_', 'sk_live_', 'sk_test_', 'sb_secret_'].map((s) => [`the bundle holds no ${s} text`, !has(s)]),
];
for (const [label, ok] of checks) console.log(`${ok ? 'ok ' : 'BAD'} ${label}`);
const bad = checks.filter(([, ok]) => !ok).length;
console.log(bad === 0 ? 'app check: OK' : `app check: NOT OK (${bad} bad)`);
process.exit(bad === 0 ? 0 : 1);
