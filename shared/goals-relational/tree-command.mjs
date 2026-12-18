import { spawnSync } from 'node:child_process';

// Delegate to the same signed CLI as other agents. Never retry via legacy File routes.
export function runTreeCommand(args, run = spawnSync) {
  const [action, ...rest] = args;
  if (!['list', 'show', 'create', 'edit', 'link', 'unlink', 'add-child', 'add-predecessor', 'add-following'].includes(action)) {
    throw new Error('Expected a goal-tree action. See docs/goals.md');
  }
  if (rest.some(arg => ['--key', '--session-id', '--tower-url', '--app-npub', '--url'].includes(arg))) {
    throw new Error('Use the current managed session binding for goal-tree commands');
  }
  const result = run('ambulando', ['flightdeck', 'goal-tree', action, ...rest, '--bot-crypto', '--json'], { stdio: 'inherit' });
  if (result.error) throw result.error;
  if (result.status == null) throw new Error('Goal command interrupted. Check saved state before retrying.');
  return result.status;
}
