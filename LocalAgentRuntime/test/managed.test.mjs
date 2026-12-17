import test from 'node:test';
import assert from 'node:assert/strict';
import { exchange, useLocalVerifier } from './peer.mjs';
import { managedBridge } from '../managed.mjs';

const model = 'gpt-oss-120b';
const prompt = JSON.stringify({ model, messages: [{ role: 'user', content: 'plaintext-canary' }] });
const answer = 'data: encrypted reply\n\ndata: [DONE]\n\n';

for (const variant of ['success', 'corrupt', 'corrupt 429', 'terminal 429', 'missing nonce', 'bad attestation']) {
  test('managed EHBP ' + variant, async t => {
    if (variant !== 'bad attestation') useLocalVerifier(t.mock);
    let id = 0, posts = 0, gets = 0, output = '', failure, verified;
    const bridge = managedBridge(async frame => {
      if (frame.t === 'managed_rejected') {
        assert.equal(variant, 'terminal 429');
        verified = 'rejected';
        return;
      }
      if (frame.t === 'managed_verified') { verified = frame.id; return; }
      if (frame.t === 'managed_error') { failure = frame; return; }
      const reply = (t, fields) => bridge.handle({ t, id: frame.id, ...fields });
      const chunk = data => reply('gw_chunk', { b64: data.toString('base64') });
      if (frame.method === 'GET') {
        gets++;
        assert.match(frame.path, /attestation\?nonce=[a-f0-9]+/);
        reply('gw_head', { status: 200, headers: { 'tinfoil-router-host': 'router-0.tinfoil.sh' } });
        chunk(Buffer.from('invalid document'));
      } else {
        posts++;
        assert.equal(frame.path, '/v1/chat/completions');
        assert.equal(frame.enclave, 'https://router-0.tinfoil.sh');
        const wire = Buffer.from(frame.ciphertext, 'base64');
        assert(!wire.includes('plaintext-canary'));
        const { request, nonce, chunks } = await exchange(frame.key, wire, answer, variant.startsWith('corrupt'));
        assert.deepEqual(request.messages, JSON.parse(prompt).messages);
        const headers = variant === 'missing nonce' ? {} : { 'ehbp-response-nonce': nonce.toString('hex') };
        reply('gw_head', { status: variant.endsWith('429') ? 429 : 200, headers });
        chunks.forEach(chunk);
      }
      reply('gw_end');
    }, () => ++id);
    await bridge.complete(prompt, model, {
      once() {}, writeHead() { return this; }, write(data) { output += Buffer.from(data); }, end() {}, destroy() {},
    });
    assert(gets > 0);
    assert.equal(posts, variant === 'bad attestation' ? 0 : 1);
    assert.equal(output, variant === 'success' ? answer : '');
    assert.equal(verified, variant === 'success' ? id : variant === 'terminal 429' ? 'rejected' : undefined);
    assert.equal(Boolean(failure), variant !== 'success');
    if (failure) {
      assert.equal(failure.reason, { corrupt: 'authentication', 'corrupt 429': 'authentication', 'terminal 429': 'rate_limited', 'missing nonce': 'missing_nonce', 'bad attestation': 'verification' }[variant]);
      assert(!JSON.stringify(failure).includes('plaintext-canary'));
    }
  });
}

for (const requested of [512, 8192]) {
  test('managed output ceiling matches encrypted request for ' + requested, async t => {
    useLocalVerifier(t.mock);
    let id = 0, verified = false, observed;
    const bridge = managedBridge(async frame => {
      if (frame.t === 'managed_verified') { verified = true; return; }
      if (frame.t !== 'gw_req') return;
      const reply = (t, fields) => bridge.handle({ t, id: frame.id, ...fields });
      const chunk = data => reply('gw_chunk', { b64: data.toString('base64') });
      if (frame.method === 'GET') {
        reply('gw_head', { status: 200, headers: { 'tinfoil-router-host': 'router-0.tinfoil.sh' } });
        chunk(Buffer.from('fixture'));
      } else {
        const { request, nonce, chunks } = await exchange(frame.key, Buffer.from(frame.ciphertext, 'base64'), answer);
        observed = [request.max_completion_tokens, frame.maxOutputTokens];
        reply('gw_head', { status: 200, headers: { 'ehbp-response-nonce': nonce.toString('hex') } });
        chunks.forEach(chunk);
      }
      reply('gw_end');
    }, () => ++id);
    await bridge.complete(JSON.stringify({ ...JSON.parse(prompt), max_completion_tokens: requested }), model, {
      once() {}, writeHead() { return this; }, write() {}, end() {}, destroy() {},
    }, 4096);
    assert.ok(verified);
    const cap = Math.min(requested, 4096);
    assert.deepEqual(observed, [cap, String(cap)]);
  });
}
