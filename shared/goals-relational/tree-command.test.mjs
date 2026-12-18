import test from 'node:test';
import assert from 'node:assert/strict';
import { runTreeCommand } from './tree-command.mjs';

test('managed linked creation keeps direction, scope and revision, propagates denial once', () => {
  const args = ['add-predecessor', 'current', '--channel', 'c', '--workspace', 'w', '--expected-revision', '5', '--name', 'Review'];
  let calls = 0;
  assert.equal(runTreeCommand(args, (program, argv) => {
    calls++;
    assert.equal(program, 'ambulando');
    assert.deepEqual(argv, ['flightdeck', 'goal-tree', ...args, '--bot-crypto', '--json']);
    return { status: 1 };
  }), 1);
  assert.equal(calls, 1);
});

test('tree blocks credential and route overrides and surfaces uncertain delivery', () => {
  for (const flag of ['--key', '--url', '--app-npub', '--tower-url', '--session-id']) {
    assert.throws(() => runTreeCommand(['list', flag, 'other']), /binding/);
  }
  assert.throws(() => runTreeCommand(['create'], () => ({ status: null })), /Check saved state/);
});
