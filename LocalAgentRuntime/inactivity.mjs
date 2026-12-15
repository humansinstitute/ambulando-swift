import { lazyStream } from '@earendil-works/pi-ai/api/lazy';

export const DEFAULT_IDLE_MS = 30 * 60_000;

// One worker per turn. Only arm while waiting for the submitted input.
export function inactivityWatch(ms = DEFAULT_IDLE_MS) {
  let timer;
  function progress() {
    timer?.refresh();
  }
  function clear() {
    clearTimeout(timer);
    timer = undefined;
  }
  async function wait(submission) {
    const expiry = new Promise(resolve => {
      timer = setTimeout(() => {
        timer = undefined;
        resolve({ status: 'failed', reason: 'worker_idle_timeout' });
      }, ms);
    });
    try {
      return await Promise.race([submission, expiry]);
    } finally {
      clear();
    }
  }
  function onEvent(event) {
    if (['text_delta', 'thinking_delta', 'toolcall_delta'].includes(event.type) && event.delta?.length) progress();
  }
  function toolAPI(api) {
    return {
      ...api,
      output(text, skipped) {
        if (text.length || skipped?.bytes > 0) progress();
        return api.output(text, skipped);
      },
    };
  }
  return { wait, progress, clear, onEvent, toolAPI };
}

// Observe Pi's decoded deltas, so raw SSE keepalives never count as work.
export function observedCompletions(watch) {
  const stream = method => (model, context, options) => lazyStream(model, async () => {
    const api = await import('@earendil-works/pi-ai/api/openai-completions');
    return api[method](model, context, options);
  }, watch);
  return { stream: stream('stream'), streamSimple: stream('streamSimple') };
}
