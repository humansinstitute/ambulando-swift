import test from 'node:test';
import assert from 'node:assert/strict';
import { inactivityWatch } from '../inactivity.mjs';

const minute = 60_000;
function clock(t) {
  let now = 0, deadline, fire;
  t.mock.method(globalThis, 'setTimeout', (callback, ms) => {
    assert.equal(ms, 30 * minute);
    fire = callback;
    const timer = { refresh() { deadline = now + ms; } };
    timer.refresh();
    return timer;
  });
  t.mock.method(globalThis, 'clearTimeout', () => { deadline = undefined; });
  return {
    tick(ms) {
      now += ms;
      if (now >= deadline) {
        deadline = undefined;
        fire();
      }
    },
    get armed() { return deadline !== undefined; },
  };
}

test('six hours of model, bash, tool start and result progress can finish normally', async t => {
  const time = clock(t);
  const watch = inactivityWatch();
  const submission = Promise.withResolvers();
  const result = watch.wait(submission.promise);
  const output = watch.toolAPI({ output: text => text });
  for (let i = 0; i < 3; i++) {
    for (const type of ['text_delta', 'thinking_delta', 'toolcall_delta']) {
      time.tick(20 * minute);
      watch.onEvent({ type, delta: 'x' });
    }
    time.tick(20 * minute);
    watch.progress();
    time.tick(20 * minute);
    assert.equal(output.output('line'), 'line');
    time.tick(20 * minute);
    watch.progress();
  }
  submission.resolve({ status: 'done' });
  assert.deepEqual(await result, { status: 'done' });
  assert.equal(time.armed, false);
});

test('heartbeat and empty output cannot postpone expiry after last real delta', async t => {
  const time = clock(t);
  const watch = inactivityWatch();
  const result = watch.wait(new Promise(() => {}));
  time.tick(29 * minute);
  watch.onEvent({ type: 'text_delta', delta: 'hello' });
  for (let i = 0; i < 30; i++) {
    watch.onEvent({ type: 'heartbeat', delta: 'ping' });
    watch.onEvent({ type: 'text_delta', delta: '' });
    watch.toolAPI({ output() {} }).output('', { bytes: 0 });
    assert.ok(time.armed);
    time.tick(minute);
  }
  assert.equal(time.armed, false);
  assert.deepEqual(await result, { status: 'failed', reason: 'worker_idle_timeout' });
});

test('Stop and rejected waits disarm the timer even with late progress', async t => {
  const time = clock(t);
  const watch = inactivityWatch();
  const submission = Promise.withResolvers();
  const result = watch.wait(submission.promise);
  watch.clear();
  watch.progress();
  assert.equal(time.armed, false);
  submission.resolve({ status: 'cancelled' });
  assert.equal((await result).status, 'cancelled');
  await assert.rejects(watch.wait(Promise.reject(new Error('fixture'))), /fixture/);
  assert.equal(time.armed, false);
});
