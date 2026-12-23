import { describe, expect, it, vi } from "vitest";

import { reloadOnStaleChunks, type StaleChunkEnvironment } from "./reload-on-stale-chunks";

function setup(start = 1_000_000) {
  const listeners: ((event: Event) => void)[] = [];
  const store = new Map<string, string>();
  let time = start;
  const reload = vi.fn();
  reloadOnStaleChunks({
    addEventListener: (_type, listener) => listeners.push(listener),
    storage: () => ({ getItem: (k) => store.get(k) ?? null, setItem: (k, v) => void store.set(k, v) }),
    reload,
    now: () => time,
  });
  const fire = () => {
    const event = new Event("vite:preloadError", { cancelable: true });
    for (const listener of listeners) listener(event);
    return event;
  };
  return { fire, reload, advance: (ms: number) => (time += ms) };
}

const blocked = () => {
  throw new Error("blocked");
};

describe("reloadOnStaleChunks", () => {
  it("reloads once when an old chunk can't be loaded, and stops Vite from throwing", () => {
    const { fire, reload } = setup();
    const event = fire();
    expect(reload).toHaveBeenCalledTimes(1);
    expect(event.defaultPrevented).toBe(true);
  });

  it("does not reload again within a minute, so a broken release shows its error", () => {
    const { fire, reload, advance } = setup();
    fire();
    advance(30_000);
    const second = fire();
    expect(reload).toHaveBeenCalledTimes(1);
    expect(second.defaultPrevented).toBe(false);
  });

  it("reloads again for a later release", () => {
    const { fire, reload, advance } = setup();
    fire();
    advance(61_000);
    fire();
    expect(reload).toHaveBeenCalledTimes(2);
  });

  it.each<[string, StaleChunkEnvironment["storage"]]>([
    ["writing is refused (storage full or blocked)", () => ({ getItem: () => null, setItem: blocked })],
    ["reading is refused", () => ({ getItem: blocked, setItem: () => undefined })],
    ["even opening storage throws", blocked],
    ["the stored value is not a time", () => ({ getItem: () => "garbage", setItem: () => undefined })],
  ])("does not reload, and does not throw, when %s", (_name, storage) => {
    const reload = vi.fn();
    let listener: ((event: Event) => void) | undefined;
    reloadOnStaleChunks({ addEventListener: (_type, l) => (listener = l), storage, reload, now: () => 1_000_000 });
    const event = new Event("vite:preloadError", { cancelable: true });
    expect(() => listener?.(event)).not.toThrow();
    expect(reload).not.toHaveBeenCalled();
    expect(event.defaultPrevented).toBe(false);
  });
});
