// Swift integration fixture. With no arguments, launch the worker against the local test peer.
import { mock } from 'node:test';
import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';
import { exchange, useLocalVerifier } from './peer.mjs';

if (!process.argv[2]) {
  useLocalVerifier(mock);
  await import('../worker.mjs');
} else {
  const event = (delta, finish_reason) => 'data: ' + JSON.stringify({
    id: 'cmpl-test', object: 'chat.completion.chunk', model: 'fixture-alternate-model',
    choices: [{ index: 0, delta, finish_reason }],
  }) + '\n\n';
  const answer = event({ role: 'assistant', content: 'Authenticated reply' }, null)
    + event({}, 'stop') + 'data: [DONE]\n\n';
  const { request, nonce, chunks } = await exchange(process.argv[2], readFileSync(0), answer);
  assert.equal(request.model, 'fixture-alternate-model');
  assert(JSON.stringify(request.messages).includes('transport-canary'));
  assert(JSON.stringify(request.messages).includes("instructions-canary"));
  assert(JSON.stringify(request.messages).includes("skill-canary"));
  process.stdout.write(Buffer.concat([nonce, ...chunks]));
}
