// After a new frontend release, a tab opened before it still runs the old index.html. When it opens a
// page whose code it has not loaded yet, it asks for an old chunk (assets/Page-<old hash>.js) that the
// new release no longer serves, and the page fails with "Failed to fetch dynamically imported module".
// Vite reports exactly this as the window event "vite:preloadError" (its documented hook for it).
// Reloading fetches the current index.html, which names the current chunks.
//
// At most one reload per minute: if the chunk is missing for another reason (a broken release, the
// network), the error then reaches the router's error page instead of reloading in a loop. Without
// usable sessionStorage there is no such guard, so then it never reloads.

const STORAGE_KEY = "cloudforge:stale-chunk-reload";
const MIN_INTERVAL_MS = 60_000;

export interface StaleChunkEnvironment {
  addEventListener: (type: "vite:preloadError", listener: (event: Event) => void) => void;
  /** Called on each event, not at start-up: even reading window.sessionStorage can throw (storage blocked). */
  storage: () => Pick<Storage, "getItem" | "setItem">;
  reload: () => void;
  now: () => number;
}

export function reloadOnStaleChunks(env: StaleChunkEnvironment): void {
  env.addEventListener("vite:preloadError", (event) => {
    const now = env.now();
    try {
      const storage = env.storage();
      const last = Number(storage.getItem(STORAGE_KEY) ?? 0);
      if (!(now - last >= MIN_INTERVAL_MS)) return; // reloaded a moment ago, or unreadable: let the error show
      storage.setItem(STORAGE_KEY, String(now));
    } catch {
      return; // storage blocked or full: without the guard, don't risk a reload loop
    }
    event.preventDefault(); // Vite then does not throw; the reload replaces the page
    env.reload();
  });
}

export function installStaleChunkReload(): void {
  reloadOnStaleChunks({
    addEventListener: (type, listener) => window.addEventListener(type, listener),
    storage: () => window.sessionStorage,
    reload: () => window.location.reload(),
    now: () => Date.now(),
  });
}
