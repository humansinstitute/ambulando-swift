import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const WORKER = join(HERE, '..', 'worker.mjs');

function spawnWorker(extraEnv = {}, entry = WORKER) {
  const child = spawn(process.execPath, [entry], {
    env: {
      PATH: process.env.PATH,
      HOME: process.env.HOME,
      TMPDIR: process.env.TMPDIR || tmpdir(),
      NODE_NO_WARNINGS: '1',
      ...extraEnv,
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const frames = [];
  let buf = '';
  const listeners = new Set();
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    buf += chunk;
    let idx;
    while ((idx = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, idx).trim();
      buf = buf.slice(idx + 1);
      if (!line) continue;
      const frame = JSON.parse(line);
      frames.push(frame);
      for (const fn of listeners) fn(frame);
    }
  });
  let stderr = '';
  child.stderr.on('data', (chunk) => { stderr += chunk.toString('utf8'); });
  const send = (obj) => child.stdin.write(`${JSON.stringify(obj)}\n`);
  const waitFor = (predicate, timeoutMs = 15_000) => new Promise((resolve, reject) => {
    const existing = frames.find(predicate);
    if (existing) return resolve(existing);
    const timer = setTimeout(() => {
      listeners.delete(onFrame);
      reject(new Error(`Timed out waiting for frame. stderr=${stderr}`));
    }, timeoutMs);
    function onFrame(frame) {
      if (predicate(frame)) {
        clearTimeout(timer);
        listeners.delete(onFrame);
        resolve(frame);
      }
    }
    listeners.add(onFrame);
  });
  return { child, frames, send, waitFor, onFrame: (fn) => listeners.add(fn), getStderr: () => stderr };
}

function sseChunks(chunks) {
  return `${chunks.map((c) => `data: ${JSON.stringify(c)}\n\n`).join('')}data: [DONE]\n\n`;
}

test('probe verifies actual @earendil-works/pi-durable 1.5.0 and secret-free env', async () => {
  const w = spawnWorker();
  const hello = await w.waitFor((f) => f.t === 'hello');
  assert.equal(hello.probe.piDurable, '1.5.0');
  assert.equal(hello.probe.piAi, '1.5.0');
  assert.equal(hello.probe.chord, '1.5.0');
  assert.equal(hello.probe.piSchema, '1.5.0');
  assert.ok(!hello.probe.envKeys.includes('OPENROUTER_API_KEY'));
  assert.ok(!hello.probe.envKeys.includes('WINGMAN_NSEC'));
  w.send({ t: 'probe' });
  const res = await w.waitFor((f) => f.t === 'probe_result');
  assert.equal(res.probe.piDurable, '1.5.0');
});

test('real Pi Durable multi-turn folder task reads files, writes summary, and enforces read-only grant',
  () => folderTask(false, 'stop'));
for (const finish of ['stop', 'length']) {
  test(`Pi Routine continues after tools and writes once before ${finish}`, () => folderTask(true, finish));
}

async function folderTask(routineStep, finish) {
  const model = routineStep ? 'deepseek/deepseek-chat' : 'test/local-model';
  const root = mkdtempSync(join(tmpdir(), 'ambulando-pi-task-'));
  const rwDir = join(root, 'workspace');
  const roDir = join(root, 'reference-ro');
  const sessionDb = join(root, 'session.sqlite');
  try {
    const { mkdirSync } = await import('node:fs');
    mkdirSync(rwDir, { recursive: true });
    mkdirSync(roDir, { recursive: true });
    writeFileSync(join(rwDir, 'notes.txt'), 'Alpha: 14\nBeta: 28\n');
    writeFileSync(join(roDir, 'policy.txt'), 'Read-only policy content\n');
    symlinkSync(join(roDir, 'policy.txt'), join(rwDir, 'link-to-ro.txt'));

    const w = spawnWorker();
    await w.waitFor((f) => f.t === 'hello');

    let turn = 0;
    w.onFrame((f) => {
      if (f.t !== 'gw_req') return;
      turn += 1;
      const body = JSON.parse(f.body);
      assert.equal(body.model, model);
      assert.ok(!('max_tokens' in body || 'max_completion_tokens' in body || 'max_output_tokens' in body));
      let chunks;
      if (turn === 1) {
        // Ask Pi Durable to read notes.txt and also attempt an illegal write to the read-only symlink!
        chunks = [
          {
            id: 'chatcmpl-1',
            object: 'chat.completion.chunk',
            model,
            choices: [{
              index: 0,
              delta: {
                role: 'assistant',
                tool_calls: [
                  { index: 0, id: 'call_read_1', type: 'function', function: { name: 'read', arguments: JSON.stringify({ path: 'notes.txt' }) } },
                  { index: 1, id: 'call_write_ro', type: 'function', function: { name: 'write', arguments: JSON.stringify({ path: 'link-to-ro.txt', content: 'HACKED' }) } },
                  { index: 2, id: 'call_bash', type: 'function', function: { name: 'bash', arguments: JSON.stringify({ command: 'printf progress' }) } },
                ],
              },
              finish_reason: null,
            }],
          },
          {
            id: 'chatcmpl-1',
            object: 'chat.completion.chunk',
            model,
            choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }],
            usage: { prompt_tokens: 40, completion_tokens: 20, total_tokens: 60 },
          },
        ];
      } else if (turn === 2) {
        // Now write the computed summary into the read-write workspace folder!
        chunks = [
          {
            id: 'chatcmpl-2',
            object: 'chat.completion.chunk',
            model,
            choices: [{
              index: 0,
              delta: {
                role: 'assistant',
                tool_calls: [
                  { index: 0, id: 'call_write_ok', type: 'function', function: { name: 'write', arguments: JSON.stringify({ path: 'summary.md', content: '# Summary\nTotal: 42\n' }) } },
                ],
              },
              finish_reason: null,
            }],
          },
          {
            id: 'chatcmpl-2',
            object: 'chat.completion.chunk',
            model,
            choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }],
            usage: { prompt_tokens: 80, completion_tokens: 25, total_tokens: 105 },
          },
        ];
      } else {
        chunks = [
          {
            id: 'chatcmpl-3',
            object: 'chat.completion.chunk',
            model,
            choices: [{ index: 0, delta: { role: 'assistant', content: 'Created summary.md with total 42; read-only folder remained protected.' }, finish_reason: null }],
          },
          {
            id: 'chatcmpl-3',
            object: 'chat.completion.chunk',
            model,
            choices: [{ index: 0, delta: {}, finish_reason: finish }],
            usage: { prompt_tokens: 100, completion_tokens: 15, total_tokens: 115 },
          },
        ];
      }
      w.send({ t: 'gw_head', id: f.id, status: 200, contentType: 'text/event-stream' });
      w.send({ t: 'gw_chunk', id: f.id, b64: Buffer.from(sseChunks(chunks), 'utf8').toString('base64') });
      w.send({ t: 'gw_end', id: f.id });
    });

    w.send({
      t: 'start',
      run: {
        routineStep,
        model: { id: model, contextWindow: 32000, maxTokens: routineStep ? 4096 : 1024 },
        workDir: rwDir,
        sessionDb,
        folders: [
          { path: rwDir, mode: 'read_write' },
          { path: roDir, mode: 'read_only' },
        ],
        unrestrictedLocal: false,
        internet: { allowed: false, mode: 'off' },
        prompt: 'Sum notes.txt into summary.md',
      },
    });

    const resultFrame = await w.waitFor((f) => f.t === 'result' || f.t === 'fatal', 20_000);
    assert.equal(resultFrame.t, 'result', `Unexpected fatal: ${JSON.stringify(resultFrame)}`);
    assert.equal(resultFrame.result.status, finish === 'stop' ? 'done' : 'failed');
    assert.equal(resultFrame.result.answer.stopReason, finish);
    assert.equal(resultFrame.result.piDurable, '1.5.0');
    assert.equal(resultFrame.result.gatewayRequests, 3);
    assert.equal(resultFrame.result.toolStats.bash, 1);
    assert.equal(resultFrame.result.toolStats.blocked, 1);
    assert.equal(readFileSync(join(rwDir, 'summary.md'), 'utf8'), '# Summary\nTotal: 42\n');
    assert.equal(readFileSync(join(roDir, 'policy.txt'), 'utf8'), 'Read-only policy content\n');
    assert.match(resultFrame.result.answer.text, /summary\.md/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

test('internet permission allows direct fetch when granted and blocks after revocation', async () => {
  const root = mkdtempSync(join(tmpdir(), 'ambulando-pi-net-'));
  const mockWeb = createServer((_req, res) => {
    res.writeHead(200, { 'content-type': 'text/plain' }).end('hello-from-web');
  });
  await new Promise((r) => mockWeb.listen(0, '127.0.0.1', r));
  const webUrl = `http://127.0.0.1:${mockWeb.address().port}/page`;
  try {
    const w = spawnWorker();
    await w.waitFor((f) => f.t === 'hello');
    let turn = 0;
    w.onFrame((f) => {
      if (f.t !== 'gw_req') return;
      turn += 1;
      let chunks;
      if (turn === 1) {
        chunks = [
          { id: 'c1', object: 'chat.completion.chunk', model: 'test/local-model', choices: [{ index: 0, delta: { role: 'assistant', tool_calls: [{ index: 0, id: 'wf1', type: 'function', function: { name: 'web_fetch', arguments: JSON.stringify({ url: webUrl }) } }] }, finish_reason: null }] },
          { id: 'c1', object: 'chat.completion.chunk', model: 'test/local-model', choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }] },
        ];
      } else if (turn === 2) {
        // Revoke internet before second fetch!
        w.send({ t: 'internet_revoked' });
        chunks = [
          { id: 'c2', object: 'chat.completion.chunk', model: 'test/local-model', choices: [{ index: 0, delta: { role: 'assistant', tool_calls: [{ index: 0, id: 'wf2', type: 'function', function: { name: 'web_fetch', arguments: JSON.stringify({ url: webUrl }) } }] }, finish_reason: null }] },
          { id: 'c2', object: 'chat.completion.chunk', model: 'test/local-model', choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }] },
        ];
      } else {
        chunks = [
          { id: 'c3', object: 'chat.completion.chunk', model: 'test/local-model', choices: [{ index: 0, delta: { role: 'assistant', content: 'First fetch succeeded, second blocked after revocation.' }, finish_reason: null }] },
          { id: 'c3', object: 'chat.completion.chunk', model: 'test/local-model', choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] },
        ];
      }
      w.send({ t: 'gw_head', id: f.id, status: 200, contentType: 'text/event-stream' });
      w.send({ t: 'gw_chunk', id: f.id, b64: Buffer.from(sseChunks(chunks), 'utf8').toString('base64') });
      w.send({ t: 'gw_end', id: f.id });
    });

    w.send({
      t: 'start',
      run: {
        model: { id: 'test/local-model', contextWindow: 32000, maxTokens: 1024 },
        workDir: root,
        sessionDb: join(root, 'session.sqlite'),
        internet: { allowed: true, mode: '24h', expiresAt: new Date(Date.now() + 86_400_000).toISOString() },
        prompt: 'Fetch the web page twice.',
      },
    });
    const res = await w.waitFor((f) => f.t === 'result' || f.t === 'fatal', 20_000);
    assert.equal(res.t, 'result');
    assert.equal(res.result.toolStats.web_fetch, 1);
    assert.equal(res.result.toolStats.blocked, 1);
  } finally {
    mockWeb.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test('cancel frame aborts an in-flight Pi Durable turn cleanly', async () => {
  const root = mkdtempSync(join(tmpdir(), 'ambulando-pi-cancel-'));
  try {
    const w = spawnWorker();
    await w.waitFor((f) => f.t === 'hello');
    w.onFrame((f) => {
      if (f.t === 'gw_req') {
        // Hold the gateway response open, then send cancel.
        setTimeout(() => w.send({ t: 'cancel' }), 50);
      }
    });
    w.send({
      t: 'start',
      run: {
        model: { id: 'test/local-model', contextWindow: 32000, maxTokens: 1024 },
        workDir: root,
        sessionDb: join(root, 'session.sqlite'),
        prompt: 'Long running request to cancel.',
      },
    });
    const res = await w.waitFor((f) => f.t === 'cancelled' || f.t === 'result' || f.t === 'fatal', 10_000);
    assert.equal(res.t, 'cancelled');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

for (const [scenario, limit, expectedPosts, stop] of [
  ['default', 256, 256, 'call_limit'],
  ['one', 1, 1, 'call_limit'],
  ['summary', 2, 2, 'call_limit'],
  ['cancelSummary', 2, 2, 'call_limit'],
  ['echo', 2, 2, 'call_limit'],
  ['unsafe', 2, 2, 'call_limit'],
  ['failedSummary', 2, 2, 'call_limit'],
  ['past64', 65, 65, 'call_limit'],
  ['large', 5000, 4, 'tool_loop'],
  ['cap', 2, 2, 'call_limit'],
  ['loop', 12, 4, 'tool_loop'],
  ['errors', 12, 3, 'tool_failures'],
  ['throttled', 21, 13, null],
  ['persistent429', 4, 3, null],
  ['longDelay', 4, 2, null],
  ['transport', 12, 1, null],
]) {
  test('managed Pi execution ' + scenario, async t => {
    const { exchange } = await import('./peer.mjs');
    const root = mkdtempSync(join(tmpdir(), 'managed-turn-'));
    const w = spawnWorker({}, join(HERE, 'local-transport.mjs'));
    t.after(() => { w.child.kill(); rmSync(root, { recursive: true, force: true }); });
    writeFileSync(join(root, 'private-canary'), 'hello');
    await w.waitFor(f => f.t === 'hello');
    let posts = 0, rejected, rejectionId;
    w.onFrame(async f => {
      if (f.t === 'managed_rejected') rejectionId = f.id;
      if (f.t !== 'gw_req') return;
      const reply = (t, fields = {}) => w.send({ t, id: f.id, ...fields });
      const chunk = data => reply('gw_chunk', { b64: data.toString('base64') });
      if (f.method === 'GET') {
        reply('gw_head', { status: 200, headers: { 'tinfoil-router-host': 'router-0.tinfoil.sh' } });
        chunk(Buffer.from('invalid document'));
      } else {
        posts++;
        if (scenario === 'cancelSummary' && posts === 2) return w.send({ t: 'cancel' });
        if (scenario === 'longDelay' && posts === 2) return reply('gw_error', { status: 429, code: 'rate_limited', retryAfter: '60' });
        if (scenario === 'persistent429' && posts >= 2) return reply('gw_error', { status: 429, code: 'rate_limited' });
        if (scenario === 'transport' || (scenario === 'failedSummary' && posts === 2)) return reply('gw_error', { status: 503, code: 'network' });
        const path = scenario === 'errors' ? 'missing-' + posts : 'private-canary';
        // Eight pairs followed by three single reads reproduce 19 tools before call 12.
        const calls = Array.from({ length: ['default', 'throttled'].includes(scenario) && posts <= 8 ? 2 : 1 }, (_, index) => {
          const distinct = ['default', 'throttled', 'past64'].includes(scenario);
          const file = distinct ? path + posts + '-' + index : path;
          if (distinct) writeFileSync(join(root, file), 'hello');
          return { index, id: 'call_' + posts + '_' + index, type: 'function',
            function: { name: 'read', arguments: JSON.stringify({ path: file }) } };
        });
        const event = (delta, finish_reason, usage) => ({
          id: 'chatcmpl-' + posts, object: 'chat.completion.chunk', model: 'fixture-alternate-model',
          choices: [{ index: 0, delta, finish_reason }], usage,
        });
        const reporting = posts === limit && limit > 1;
        const content = scenario === 'echo' ? 'hello' : scenario === 'unsafe' ? '<think>private-canary</think>' : 'Found a note. Pending review. Check the note next.';
        const summarize = (reporting && scenario !== 'cap') || (scenario === 'throttled' && posts === 13);
        const answer = sseChunks([event({ role: 'assistant', ...(summarize ?
          { content, reasoning_content: 'private-canary' } : { tool_calls: calls }) }, null),
          event({}, summarize ? 'stop' : 'tool_calls', { prompt_tokens: 14, completion_tokens: 6, total_tokens: 20 })]);
        const { request, nonce, chunks } = await exchange(f.key, Buffer.from(f.ciphertext, 'base64'), answer);
        if (scenario === 'throttled') {
          if (posts === 12) rejected = { request, ciphertext: f.ciphertext, id: f.id };
          if (posts === 13) {
            assert.equal(rejectionId, rejected.id);
            assert.deepEqual(request, rejected.request);
            assert.notEqual(f.ciphertext, rejected.ciphertext);
          }
        }
        if (reporting) {
          assert.equal(request.tools, undefined);
          assert.match(request.messages.at(-1).content, /verified findings/);
        }
        reply('gw_head', { status: scenario === 'throttled' && posts === 12 ? 429 : 200, headers: { 'content-type': 'text/event-stream', 'ehbp-response-nonce': nonce.toString('hex') } });
        chunks.forEach(chunk);
      }
      reply('gw_end');
    });
    w.send({ t: 'start', run: {
      managedTinfoil: true, managedCallLimit: scenario === 'default' ? undefined : limit, model: { id: 'fixture-alternate-model' },
      prompt: 'private-canary', workDir: root, sessionDb: join(root, 'session.sqlite'),
    } });
    const frame = await w.waitFor(f => ['cancelled', 'result', 'fatal'].includes(f.t), 30000);
    assert.equal(posts, expectedPosts);
    if (scenario === 'cancelSummary') {
      assert.equal(frame.t, 'cancelled');
      return;
    }
    const result = frame.result;
    assert.equal(result.metrics.stop, stop);
    assert.equal(result.metrics.limit, limit);
    if (stop === 'call_limit') {
      assert.equal(result.status, 'failed');
      assert.match(result.answer.text, ['default', 'summary', 'past64'].includes(scenario) ? /Found a note/ : /read × 1/);
      assert.ok(!JSON.stringify(result).includes('private-canary'));
    }
    assert.equal(result.metrics.calls, posts);
    assert.equal(result.metrics.retries, ['throttled', 'persistent429'].includes(scenario) ? 1 : 0);
    if (scenario === 'throttled') assert.equal(result.status, 'done');
    const expectedTools = { default: 263, throttled: 19, past64: 64, large: 3, loop: 3, transport: 0, errors: 3 };
    assert.equal(result.metrics.tools, expectedTools[scenario] ?? 1);
    assert.equal(result.metrics.tokens, scenario === 'transport' ? null : ['failedSummary', 'persistent429', 'longDelay'].includes(scenario) ? 20 : scenario === 'throttled' ? 240 : posts * 20);
    assert.ok(!JSON.stringify(result.metrics).includes('private-canary'));
  });
}

async function timedWorker(t, routineStep = false) {
  const root = mkdtempSync(join(tmpdir(), 'ambulando-pi-clock-'));
  const w = spawnWorker({}, join(HERE, 'turn-clock.mjs'));
  t.after(() => {
    if (w.child.exitCode === null) w.child.kill();
    rmSync(root, { recursive: true, force: true });
  });
  const exit = new Promise(resolve => w.child.once('exit', resolve));
  await w.waitFor(f => f.t === 'hello');
  w.send({ t: 'start', run: {
    model: { id: 'test/local-model', contextWindow: 32000, maxTokens: 1024 },
    workDir: root, sessionDb: join(root, 'session.sqlite'), prompt: 'Wait', routineStep,
  } });
  const { id } = await w.waitFor(f => f.t === 'gw_req');
  w.send({ t: 'gw_head', id, contentType: 'text/event-stream' });
  return {
    advance: minutes => w.send({ t: 'advance', ms: minutes * 60_000 }),
    chunk: text => w.send({ t: 'gw_chunk', id, b64: Buffer.from(text).toString('base64') }),
    end: () => w.send({ t: 'gw_end', id }),
    interrupt: () => w.send({ t: 'gw_error', id, code: 'gateway_transport_error', message: 'private diagnostic' }),
    refreshed: minutes => w.waitFor(f => f.t === 'refreshed' && f.now === minutes * 60_000),
    async result() {
      const frame = await w.waitFor(f => ['result', 'cancelled', 'fatal'].includes(f.t));
      assert.equal(frame.t, 'result');
      assert.equal(await exit, 0);
      return frame.result;
    },
  };
}

test('Routine keeps public deltas on transport loss without replay', { timeout: 15000 }, async t => {
  const worker = await timedWorker(t, true);
  const content = 'Résumé 🧭安全\n'.repeat(10000);
  worker.chunk('data: ' + JSON.stringify({
    id: 'lost', object: 'chat.completion.chunk', model: 'test/local-model',
    choices: [{ index: 0, delta: { role: 'assistant', reasoning: 'private', content: '<think>hidden</think>' + content }, finish_reason: null }],
  }) + '\n\n');
  worker.interrupt();
  const result = await worker.result();
  assert.equal(result.status, 'failed');
  assert.equal(result.gatewayRequests, 1);
  assert.ok(result.answer?.text === content);
  assert.deepEqual(result.entries, []);
});

test('interruption inside a reasoning block leaves no public answer', async t => {
  const worker = await timedWorker(t, true);
  worker.chunk('data: ' + JSON.stringify({
    id: 'private', object: 'chat.completion.chunk', model: 'test/local-model',
    choices: [{ index: 0, delta: { role: 'assistant', content: '<think>private-canary' }, finish_reason: 'length' }],
  }) + '\n\n');
  worker.end();
  const result = await worker.result();
  assert.equal(result.status, 'failed');
  assert.ok(!result.answer?.text);
  assert.ok(!JSON.stringify(result).includes('private-canary'));
});

test('Pi aborts a stalled turn and exits despite SSE heartbeats', { timeout: 15000 }, async t => {
  const worker = await timedWorker(t);
  for (let i = 0; i < 30; i++) {
    worker.chunk(': ping\n\n');
    worker.advance(1);
  }
  const result = await worker.result();
  assert.equal(result.status, 'failed');
  assert.equal(result.reason, 'worker_idle_timeout');
});

test('decoded model deltas keep a Pi turn alive over six simulated hours', { timeout: 15000 }, async t => {
  const worker = await timedWorker(t);
  const event = (delta, finish_reason = null) => ({
    id: 'chatcmpl-long', object: 'chat.completion.chunk', model: 'test/local-model',
    choices: [{ index: 0, delta, finish_reason }],
  });
  for (let minutes = 20; minutes <= 360; minutes += 20) {
    worker.advance(20);
    worker.chunk('data: ' + JSON.stringify(event({ content: 'x' })) + '\n\n');
    await worker.refreshed(minutes);
  }
  worker.chunk(sseChunks([event({}, 'stop')]));
  worker.end();
  const result = await worker.result();
  assert.equal(result.status, 'done');
  assert.equal(result.answer.text, 'x'.repeat(18));
});

for (const [finish, error] of [
  ['stop', undefined], ['mixed', 'pending_tool'], ['end', undefined], ['length', 'non_final_stop'],
  ['tool_calls', 'non_final_stop'], ['content_filter', 'content_filter'], [null, 'missing_finish'],
]) {
  test(`Routine worker checks provider finish ${finish}`, { timeout: 15000 }, async t => {
    const worker = await timedWorker(t, true);
    const event = (delta, finish_reason) => ({
      id: 'c1', object: 'chat.completion.chunk', model: 'test/local-model',
      choices: [{ index: 0, delta, finish_reason }],
    });
    const delta = { role: 'assistant', content: 'fixture', reasoning: 'hidden' };
    if (finish === 'mixed') {
      delta.tool_calls = [{ index: 0, id: 'pending', type: 'function', function: { name: 'read', arguments: '{}' } }];
    }
    worker.chunk(sseChunks([event(delta, null), event({}, finish === 'mixed' ? 'stop' : finish)]));
    worker.end();
    const result = await worker.result();
    assert.equal(result.gatewayRequests, 1);
    assert.equal(result.completionError, error);
    if (finish === null || finish === 'length') assert.equal(result.answer?.text, 'fixture');
    if (error) assert.notEqual(result.status, 'done');
    else {
      assert.equal(result.status, 'done');
      assert.equal(result.answer.text, 'fixture');
      assert.equal(result.answer.stopReason, 'stop');
    }
  });
}

test('Routine save accepts one typed call only and never loads coding tools', async () => {
  for (const names of [['save_step_data'], ['bash'], ['read'], ['write'], ['web_fetch'],
                       ['unknown'], ['save_step_data', 'bash'], ['save_step_data', 'save_step_data'], []]) {
    const root = mkdtempSync(join(tmpdir(), 'routine-save-'));
    const w = spawnWorker();
    try {
      w.send({ t: 'start', run: { model: { id: 'fixture/model' }, routineStep: true, routineOnly: true,
        routineSave: 'repair', unrestrictedLocal: false, workDir: root, prompt: 'untrusted', instructions: 'secret' } });
      const { id, body } = await w.waitFor(f => f.t === 'gw_req');
      const request = JSON.parse(body);
      assert.equal(request.model, 'fixture/model');
      assert.deepEqual(request.tools.map(t => t.function.name), ['save_step_data']);
      assert.deepEqual(request.tools[0].function.parameters.required, ['data']);
      assert.equal(body.includes('secret'), false);
      const tool_calls = names.map(name => ({ type: 'function', function: { name, arguments: '{"data":{"score":42}}' } }));
      const reply = { choices: [{ finish_reason: 'tool_calls', message: { content: '{"score":99}', tool_calls } }] };
      w.send({ t: 'gw_head', id, contentType: 'application/json' });
      w.send({ t: 'gw_chunk', id, b64: Buffer.from(JSON.stringify(reply)).toString('base64') });
      w.send({ t: 'gw_end', id });
      const terminal = await w.waitFor(f => ['result', 'fatal'].includes(f.t));
      if (names.length === 1 && names[0] === 'save_step_data') assert.deepEqual(terminal.result.stepData, { score: 42 });
      else assert.equal(terminal.t, 'fatal');
      assert.equal(w.frames.filter(f => f.t === 'gw_req').length, 1);
      assert.equal(w.frames.some(f => f.t === 'tool_req'), false);
    } finally {
      w.child.kill();
      rmSync(root, { recursive: true, force: true });
    }
  }
});
