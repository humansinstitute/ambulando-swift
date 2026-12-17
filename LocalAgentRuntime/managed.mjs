import { setTimeout as sleep } from 'node:timers/promises';
// Virtual SDK origin. Only relative relay paths cross stdio. Swift owns the actual destination.
const relay = 'https://bridge.invalid/v1/relay';

export function managedBridge(send, nextId) {
  const pending = new Map();

  async function hostFetch(input, init, onPost, onRejected) {
    const request = new Request(input, init);
    if (!request.url.startsWith(relay + '/')) throw new Error('Unexpected relay destination');
    const id = nextId();
    const frame = { t: 'gw_req', id, method: request.method, path: request.url.slice(relay.length) };
    if (request.method === 'POST') {
      const cap = onPost(id);
      if (cap !== undefined) frame.maxOutputTokens = String(cap);
      frame.key = request.headers.get('ehbp-encapsulated-key');
      frame.enclave = request.headers.get('x-tinfoil-enclave-url');
      if (!frame.key || !frame.enclave) throw new Error('Missing EHBP headers');
      frame.ciphertext = Buffer.from(await request.arrayBuffer()).toString('base64');
    }
    request.signal.throwIfAborted();
    return new Promise((resolve, reject) => {
      let stream;
      const body = new ReadableStream({
        start(controller) { stream = controller; },
        cancel() { pending.delete(id); },
      });
      function fail(error) {
        pending.delete(id);
        reject(error);
        stream.error(error);
      }
      request.signal.addEventListener('abort', () => fail(request.signal.reason), { once: true });
      pending.set(id, (reply) => {
        switch (reply.t) {
          case 'gw_head':
            try {
              resolve(new Response(body, { status: reply.status, headers: reply.headers }));
            } catch (error) {
              fail(error);
            }
            break;
          case 'gw_chunk':
            stream.enqueue(Buffer.from(reply.b64, 'base64'));
            break;
          case 'gw_end':
            pending.delete(id);
            stream.close();
            break;
          case 'gw_error':
            if (reply.status === 429 && reply.code === 'rate_limited') {
              onRejected?.(reply.retryAfter);
            }
            fail(new Error(reply.code));
            break;
        }
      });
      send(frame);
    });
  }

  async function complete(body, model, res, limit, reserveRetry) {
    // Retry only an explicit rejection before exposing any bytes to Pi. Each
    // attempt gets fresh attestation, ciphertext, host signature and call ID.
    let rejected = false, retryAfter;
    function throttled(delay) { rejected = true; retryAfter = delay; }
    let cap;
    let router, postId, stage = 'setup';
    const controller = new AbortController();
    res.once('close', () => controller.abort());
    const { signal } = controller;
    const sealedFetch = (input, init) => hostFetch(input, init, id => {
      if (postId !== undefined) throw new Error('Refusing inference replay');
      postId = id;
      return cap;
    }, throttled);
    try {
      const payload = JSON.parse(body);
      if (payload.model !== model) throw new Error('Model mismatch');
      if (Number.isSafeInteger(limit) && limit > 0) {
        // Match the relay's enforceable output limit to the encrypted request.
        // Pi can request a smaller completion, including for compaction.
        const field = 'max_completion_tokens' in payload ? 'max_completion_tokens' : 'max_tokens';
        const requested = payload[field];
        cap = Number.isSafeInteger(requested) && requested > 0 ? Math.min(requested, limit) : limit;
        payload[field] = cap;
        body = JSON.stringify(payload);
      }
      const { RouterHTTPClient, attestationRelay, routerAttestationRelay } = await import('tinfoil');
      stage = 'attestation';
      router = await RouterHTTPClient.create({
        signal,
        transport: { kind: 'ehbp', proxyURL: relay + '/', fetch: sealedFetch },
        fetchAttestation: attestationRelay(relay, { fetch: hostFetch }),
        fetchRouterAttestation: routerAttestationRelay(relay, { fetch: hostFetch }),
      });
      await router.ensureVerified({ signal });
      stage = 'inference';
      const response = await router.fetch(router.baseURL + 'v1/chat/completions', {
        method: 'POST', body, signal,
        headers: { 'content-type': 'application/json', 'x-tinfoil-model': model },
      });
      stage = 'response';
      if (response.status === 429) {
        // Authentication/truncation failures while draining must never retry.
        for await (const _ of response.body) { /* discard error details */ }
        send({ t: 'managed_rejected', id: postId });
        if (reserveRetry) {
          throttled(response.headers.get('retry-after'));
          throw new Error('rate_limited');
        }
        send({ t: 'managed_error', id: postId, stage, reason: 'rate_limited', status: 429 });
        return res.writeHead(400, { 'content-type': 'application/json' }).end('{"error":{"message":"Rate limited"}}');
      }
      if (!response.ok) {
        send({ t: 'managed_error', id: postId, stage, reason: 'http', status: response.status });
      }
      res.writeHead(response.status, { 'content-type': response.headers.get('content-type') || 'text/event-stream' });
      for await (const chunk of response.body) res.write(chunk);
      if (response.ok) send({ t: 'managed_verified', id: postId });
      res.end();
    } catch (error) {
      if (rejected && reserveRetry && !signal.aborted && !res.headersSent) {
        const seconds = retryAfter == null ? 1 : /^\d+$/.test(retryAfter) ? Number(retryAfter) : Infinity;
        if (seconds <= 5) {
          await sleep(Math.max(1, seconds) * 1000, undefined, { signal }).catch(() => {});
          if (signal.aborted) return;
          if (reserveRetry()) return complete(body, model, res, limit);
        }
        send({ t: 'managed_error', id: postId, stage: 'response', reason: 'rate_limited', status: 429 });
        return res.writeHead(400, { 'content-type': 'application/json' }).end('{"error":{"message":"Rate limited"}}');
      }
      // No provider text, request URLs, or stack traces cross the worker boundary.
      const reason = failureReason(error, stage);
      const code = stage === 'attestation' ? 'managed_attestation_failed' : 'managed_transport_failed';
      send({ t: 'managed_error', id: postId, code, stage, reason });
      if (res.destroyed) return;
      if (res.headersSent) res.destroy();
      else res.writeHead(400, { 'content-type': 'application/json' }).end(JSON.stringify({ error: { code, message: `Managed inference failed during ${stage} (${reason}).` } }));
    } finally {
      await router?.close();
    }
  }
  return { complete, handle: frame => pending.get(frame.id)?.(frame) };
}

// SDKs can wrap an EHBP error in a higher-level transport exception.
function failureReason(error, stage) {
  for (let i = 0; error && i < 5; error = error.cause, i++) {
    switch (error.name) {
      case 'MissingResponseNonceError': return 'missing_nonce';
      case 'InvalidResponseNonceError': return 'invalid_response';
      case 'AeadDecryptFailedError': return 'authentication';
      case 'FramingTruncatedError': return 'interrupted';
      case 'AbortError': return 'cancelled';
      case 'TimeoutError': return 'timeout';
    }
    if (error.message === 'Model mismatch') return 'model_mismatch';
    if (error.message === 'Missing EHBP headers') return 'missing_headers';
  }
  return stage === 'attestation' ? 'verification' : 'managed_transport_failed';
}
