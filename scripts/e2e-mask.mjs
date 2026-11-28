#!/usr/bin/env node
/**
 * The e2e iOS workflow's log guard (.github/workflows/e2e-ios.yml), tested in
 * tests/e2eWorkflow.test.mjs. The repository is public, so its Actions logs are public.
 *
 *   node scripts/e2e-mask.mjs <file written by eas env:pull>
 *
 * Prints one GitHub ::add-mask:: command for every value whose name does not start with
 * EXPO_PUBLIC_ (those are in the app anyway), one per line of a multi-line value, and for the
 * whole line too, so a value line that looks like NAME= is still covered. Prints nothing else.
 */
import { readFileSync } from 'node:fs';

let isPublic = false;
for (const line of readFileSync(process.argv[2], 'utf8').split(/\r?\n/)) {
  const m = line.match(/^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
  // A line that is not NAME=value is the rest of the value above it.
  if (m) isPublic = m[1].startsWith('EXPO_PUBLIC_');
  if (isPublic) continue;
  for (const s of new Set([line, m ? m[2] : line])) if (s.trim() !== '') console.log(`::add-mask::${s}`);
}
