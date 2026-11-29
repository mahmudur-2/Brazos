# HANDOFF

Resume: read this file, then `git log -30 --oneline` and `git status`. Git owns branch, HEAD and tree;
older versions of this file are in git history. Rewritten 2026-11-28 by the directing chat of the
night repair run (01:25 to 13:25 EST). Private records on the owner's PC, not in git (this repository
is public), all in `%USERPROFILE%\runs\night-2026-11-28\`: `STATE.md` (the night's full record, newest
first), `LOOK-SHEET.md` (look rules and forks), `WORDS-A2.md` (changed sentences), `APPLE-PACK.md`
(privacy answers, review notes, the owner's Apple steps). The Codex audit:
`%USERPROFILE%\runs\production-36h\codex-audit\REPORT.md`. To the owner: Simplified English, his
steps in the chat, never "read this document".
Every chat: the owner's only rule file is `%USERPROFILE%\OneDrive\Desktop\FINAL Orchestration Instructions.txt`
(ignore all other rules). The newest lean next-chat hand-over and the way to write the next one:
`%USERPROFILE%\.claude\projects\C--Users-mdmah-BRAZOS\handoffs\` (newest folder, part F).

## Now

**The night run (2026-11-28).** It repaired the roots of the Codex audit (10 of 15 packets read:
not safe for real money). Test money only; nothing went to production, Apple or real money; no paid
Expo build. All of it is on `mainexpo` (list: `git log --oneline 807e443c^..`):
- Server roots S1 to S9: S1 Stripe truth before a new charge; S2 each payout from its own charge;
  S3 one account lock, recheck after it; S4 money still owed after disputes and hand refunds, and
  the deletion checks; S5 an admin acts on the exact card he read; S6 start, completion and release
  are real; S7 the Stripe event scan; S8 privacy (completion proof in the private bucket `job-proof`
  through 6-hour signed links; Remove Photo removes the file); S9 pipeline (staging writes only
  after the database tests; a staging-only check; the gate counts every file).
- App orders A1 to A7: A1 Apple blockers (Delete Account at the Terms gate; no email sign-in on a
  production build); A2 true money words; A3 session and account switch; A5 clean-up (dead screens,
  exports, styles); A6 Block beside each Report; A7 the Blocked People list. Look orders 1 and 2.
- E1: the robot phone test builds the tested commit on GitHub's free Mac (no paid build).
- Gemini's second review of S1, S2, S3, S4, S5 with S6, and S8 was answered claim by claim: true
  claims repaired in the unpushed migrations before the push; the rest is in `docs/BACKLOG.md`.

**Staging** has the seven new migrations `20261128010000`, `020000`, `030000`, `040000`, `050000`,
`080000`, `090000` and the redeployed edge functions (create-payment, process-settlements,
send-push). The scan flags none of the seven. Never edit an applied migration.

**Production does NOT have them.** It has everything up to the owner's press of 2026-11-18 (run
44228429661, Production #6; run 44251665034 made his account the admin). It still reports "failed"
for one Stripe event in another API version: S7 repairs that in code, and it reaches production
with the next press. Test money: Stripe sandbox "Brazos production". Phone sign-in through Twilio
Verify; email sign-in off.

**Last checks:** local database tests 104 files / 4003 tests PASS (db:reset, db:types no diff);
`npm run verify` 1990 of 1990 before the two closing documents commits; GitHub CI, pgTAP and
Staging pipeline green on the push. Phone run 1 (46118165498): 10 of 10 flows.
Robot phone test on the final code: run 46136620892 (commit e00fd557, the server push): success,
10 of 10 flows `[Passed]`, none failed, ended 08:01 EST 2026-11-28.
Not proved: a real iPhone, real money, a person on production. A completion video cannot be driven
on the simulator.

**Phones:** TestFlight build 11 (1.0.0) = production, the old look, no update. Builds 9 and 10 =
staging, channel `testflight`: the owner's yes gave them update group
`230a003c-7d4e-4045-a8ec-5545bdedae2f` (2026-11-28, commit e2a9011f: all of the night run); the one
before was `cd09d3cc-cfb0-449b-9a99-27ee1b82c152` (2026-11-18). The update recipe: project memory
`brazos-ota-update-recipe` (or `git show 807e443c:HANDOFF.md`). An update carries ALL app code since
the build; the privacy manifest reaches a phone only with a new store build.

## Blocked

Only the owner does these; a chat refuses each.

1. Company (LLC): PARKED for later by the owner (2026-11-28). It comes before live Stripe keys.
2. Live Stripe keys: parked with the LLC; after it and the steps of item 10.
3. Stripe API version: he signs in to Stripe in Chrome, then says "do the Stripe setting" (default
   2026-08-26.dahlia in "Brazos production"; his yes is given; only that version).
4. ONE Production press (button and approval are his). It brings the seven migrations and the
   functions. Press only while his list shows no payout waiting on an unknown answer; no
   `allow_destructive` needed. After it: one `event_scan_gap` line may show (very likely a false
   alarm); each open card dispute is pushed once; the old app cannot make admin decisions ("Update
   the app to decide this.") until the app update; then a developer runs
   `select public.repair_suspended_jobs();` on staging and production.
5. App update or store build: his yes each time (the staging builds got the 2026-11-28 update; his
   look test on build 10 is his step). The migration must reach production BEFORE the app
   update (the new app calls new server functions). No update before a green phone run on the same
   commit. One store build before the public date (2027-01-01); Apple needs a new build.
6. After the store build is on the phones: one small migration closes the old public proof path
   and the old cancel path (`docs/BACKLOG.md`).
7. Website: DONE 2026-11-28 with his yes (Worker `brazos`, version 32169f94; undo: `npx wrangler
   rollback 8124aec4-129d-42b5-b2c9-4df35358b483 --name brazos` in `%USERPROFILE%\runs\web-live`).
8. Look: forks A to D in `LOOK-SHEET.md`; keep or undo the two gold-to-mint changes 1.1 and 1.2
   (pictures sent). Two product forks: chat pushes without the sender's name and text; should an
   automatic approval also end the time to report an issue (today only his own Approve does).
9. Lawyer lines: Privacy Policy ~133-136 (public buckets) and ~304-305 (files not removed) are out
   of date; Terms: the 7-day release vs the suspended-customer hold, the fee "before you confirm"
   with no figure, a fee resting only on the worker's start mark, "72 hours of being told" vs a
   skipped notice; the texts name email sign-in and "message" reports (`APPLE-PACK.md`).
10. Before real money: the Codex review (Next 1) and its repairs; close by hand the test-mode
    payments Stripe can no longer read and clear the stored Stripe test ids; delete the test proof
    folders; the read-only check of rows a partly lost dispute marked refunded (query in the S4
    builder's report; `docs/BACKLOG.md`).
11. Apple: the steps of `APPLE-PACK.md` part 4 (reviewer sign-in = the test number of a Production
    press, valid 7 days; a second account for a full trade; keep `PRODUCTION_TEST_OTP`).
12. Receipts: a phone user gets no email (a small feature, a domain, his Resend values).
13. From earlier, not checked: release the rented Twilio number; owner items O2 to O8 in
    `docs/lean/AUDIT-LEDGER.md`.

## Next

1. After 2026-11-29 05:00 (his yes is given): Codex at xhigh on packets P10 to P14 of the audit and
   on the night's repair diff (`807e443c^..` to the closing HANDOFF commit). A true finding becomes a
   new migration, never an edit of a pushed one.
2. `docs/BACKLOG.md`. First the money lines of 2026-11-28 (S2b payout notes, P4-06, the fee on the
   start mark), the 51 Deno type errors in process-settlements, the scan's policy gap.
3. Did not fit tonight: the Deno types-only order; a redraw of the changed picture states; the look
   judge's other findings (`LOOK-SHEET.md`).
4. After the press: the production phone test of the earlier plan (start, complete and release with
   test money; then remove "TEST job delete later" by an allowed path). Still open: staging removal
   (after the robot tests have a new place), email receipts.
5. A phone run: `gh workflow run e2e-ios.yml --ref mainexpo` builds the commit on GitHub's free Mac
   and runs 10 flows against staging, about 2.5 hours, one at a time (a second start cancels a
   running one; no server push while one runs). `-f build_id=<id>` tests an EAS build instead.
   Result: `gh run view <id> --log`, search `[Passed]` and `[Failed]`. Only a simulator or phone run
   proves a layout on the iPhone.
6. Read results: `gh run view <id> --json status,conclusion,jobs` (`--log-failed` after the end).
   No push to `mainexpo` while a Production run is active. `npm run db:test` needs Docker Desktop
   and `npx supabase start`.
7. Rules: `CLAUDE.md`. Helpers and critics: project memory `brazos-helper-spawn-rules` and
   `brazos-codex-critics-astra-sol`. No part-refunds by hand in Stripe (owner, 2026-11-15).

## Revert

- One change: `git revert <hash>` (list: `git log --oneline 807e443c^..`). A migration that staging
  applied is undone only by a NEW migration dated after `20261128090000`, never by `git revert` or
  an edit.
- The server repairs: the seven migrations, the three functions and the app code that calls the new
  server functions belong together (S5, S6, S6b and S8 R1, R2 commits change both; list: `git log
  --oneline 807e443c^.. -- supabase/`). Undo them as a group: a new migration that restores the
  earlier function bodies, plus `git revert` of those commits, then a push.
- Pipeline (S9, no database): `git revert 8e75402b 59b5c604 e24bcc11 e9c02431 b6278575`.
- Phone test on the free Mac (E1): `git revert ebfbbc51 aa633346`.
- The two gold-to-mint changes, with his word: `git revert b6c67225 fd3a603e`. Each look commit
  stands alone.
- The app update of 2026-11-28 (staging builds only), with his yes: `eas update:republish --group
  cd09d3cc-cfb0-449b-9a99-27ee1b82c152` (back to 2026-11-18) or `eas update:roll-back-to-embedded
  --channel testflight`.
- Production: a press is undone by a new migration and a new press. The simplest full undo while
  the project has no users: the owner deletes `brazos-production` and makes a new one (new ref in
  `scripts/supabase-ref.mjs`).
- Older: the whole lean run, tag `pre-lean-2026-11`; website and legal texts, `git revert 29554fb`
  (the live site rolls back in Cloudflare); `064c003` keeps `PRIVACY_VERSION` in step with the text.
