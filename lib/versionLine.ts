/**
 * Look order 2.5 (2026-11-28) — WHICH CODE THIS PHONE RUNS. The quiet line at the foot of the Profile
 * hub: the app version, and while an over-the-air update runs, the first 8 characters of its id, so
 * a person can tell whether the phone loaded the update.
 */
type UpdatesModule = { updateId?: string | null };

function loadUpdates(): UpdatesModule | null {
  try {
    return require('expo-updates') as UpdatesModule;
  } catch {
    return null;
  }
}

/** The id of the code this launch runs; null where expo-updates cannot say (development, web). */
export function runningUpdateId(): string | null {
  return loadUpdates()?.updateId ?? null;
}

export function versionLine(version: string, updateId: string | null): string {
  return updateId ? `Version ${version} · Update ${updateId.slice(0, 8)}` : `Version ${version}`;
}
