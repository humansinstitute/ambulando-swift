import { createInterface } from 'node:readline';

// Advance only the turn timer. Network requests and process cleanup use real time.
const schedule = globalThis.setTimeout;
let now = 0, deadline, expire, turnTimer;
globalThis.setTimeout = (fn, ms, ...args) => {
  if (ms !== 30 * 60_000) return schedule(fn, ms, ...args);
  expire = fn;
  deadline = now + ms;
  turnTimer = {
    refresh() {
      deadline = now + ms;
      console.log(JSON.stringify({ t: 'refreshed', now }));
    },
  };
  return turnTimer;
};
const clear = globalThis.clearTimeout;
globalThis.clearTimeout = timer => {
  if (timer === turnTimer) deadline = undefined;
  else clear(timer);
};
createInterface({ input: process.stdin }).on('line', line => {
  const frame = JSON.parse(line);
  if (frame.t !== 'advance') return;
  now += frame.ms;
  if (now >= deadline) {
    deadline = undefined;
    expire();
  }
});
await import('../worker.mjs');
