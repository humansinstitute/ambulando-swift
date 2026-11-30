// Regenerates app-data-parity-v2.json and app-data-release-v5.2.json from the reference implementation
// (ambulando/sol src/app-data, commit beb2527, release manifest v5.2 against tower 76e9762).
// Usage: node generate-app-data-parity-v2.mjs <path to sol checkout> <output directory>
import { pathToFileURL } from 'node:url';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';

const [sol, out] = process.argv.slice(2);
if (!sol || !out) throw new Error('usage: node generate-app-data-parity-v2.mjs <sol checkout> <output directory>');
const load = name => import(pathToFileURL(join(sol, 'src/app-data', name)).href);
const idx = await load('index.js');
const { CODECS, NEW_ROW_KEYS, derivedRowId, batchRequest, capabilitiesRequest, mutationRequest, parseCapabilitiesResponse, queryRequest, readRequest,
  routeFromCapabilities, syncRequest, toGeneric, toTyped, manifestArtefact, commands } = idx;

const WS = '2e5caefd-dd65-45d2-b747-ee874e8e5fc9', APP = 'npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5', ACTOR = 'a942733d-a8b4-44d2-b18f-6a1ef8c1f4d9';
const ctx = { workspaceId: WS, appNpub: APP };
const u = n => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const TASK = u(40), SCOPE = u(30), CHANNEL = u(21);
const artefact = manifestArtefact();

const typed = (resourceType, resourceId, viewed, version) => ({ workspace_id: WS, viewer_actor_id: ACTOR, resource_type: resourceType, resource_id: resourceId, scope_id: SCOPE, channel_id: CHANNEL,
  viewed_activity_version: viewed, row_version: version, created_at: '2026-11-01T10:00:00.123456+00:00', updated_at: '2026-11-02T10:00:00.654321+00:00' });
const codec = [typed('task', TASK, 17, 4), typed('thread', u(41), 0, 1), typed('document', u(42), 9007199254740991, 2)].map(t => {
  const { key, data } = toGeneric('resource_view_state', t);
  const stored = { id: key, workspace_id: WS, row_version: String(t.row_version), created_at: t.created_at, created_by_actor_id: ACTOR, updated_at: t.updated_at, updated_by_actor_id: ACTOR,
    deleted_at: null, container_id: null, ...data };
  return { family: 'resource_view_state', typed: t, key, data, stored, back: toTyped('resource_view_state', stored) };
});
const derived = [['resource_view_state', 'task', TASK], ['resource_view_state', 'thread', u(41)], ['resource_view_state', 'document', u(42)]].map(parts => ({ parts, id: derivedRowId(...parts) }));

const viewData = { resource_type: 'task', resource_id: TASK, scope_id: SCOPE, channel_id: CHANNEL, viewed_activity_version: '17' };
const reqInputs = [
  { name: 'insert', family: 'resource_view_state', op: 'insert', key: NEW_ROW_KEYS.resource_view_state({ resourceType: 'task', resourceId: TASK }), mutationId: 'mut-1', data: viewData },
  { name: 'update', family: 'resource_view_state', op: 'update', key: u(1), mutationId: 'mut-2', expectedRowVersion: 4, data: { viewed_activity_version: '20' } },
  { name: 'delete', family: 'resource_view_state', op: 'delete', key: u(1), mutationId: 'mut-3', expectedRowVersion: 5 },
];
const requests = reqInputs.map(input => ({ name: input.name, input, request: mutationRequest(ctx, input) }));
const queries = [
  { opts: { where: [{ column: 'resource_type', op: 'eq', value: 'task' }, { column: 'resource_id', op: 'eq', value: TASK }], limit: 5 } },
  { opts: {} },
].map(q => ({ family: 'resource_view_state', ...q, request: queryRequest(ctx, 'resource_view_state', q.opts) }));
const sync = [syncRequest(ctx, { cursor: 'c', limit: 50 }), syncRequest(ctx, {})];
const batch = (() => {
  const ops = [{ family: 'resource_view_state', op: 'update', key: u(1), expectedRowVersion: 2, data: { viewed_activity_version: '30' } },
    { family: 'resource_view_state', op: 'insert', key: u(2), data: viewData }];
  return { ops, request: batchRequest(ctx, { mutationId: 'batch-1', ops }) };
})();
const read = readRequest(ctx, 'resource_view_state', u(1));

const plan = (name, p) => ({ name, plan: p });
const existing = { id: u(8), row_version: 4, viewed_activity_version: '17' };
const plans = [
  plan('view-new', commands.planViewAdvance({ existing: null, resourceType: 'task', resourceId: TASK, scopeId: SCOPE, channelId: CHANNEL, activityVersion: '17', mutationId: 'm4' })),
  plan('view-behind', commands.planViewAdvance({ existing, resourceType: 'task', resourceId: TASK, scopeId: SCOPE, channelId: CHANNEL, activityVersion: '12', mutationId: 'm5' })),
  plan('view-equal', commands.planViewAdvance({ existing, resourceType: 'task', resourceId: TASK, scopeId: SCOPE, channelId: CHANNEL, activityVersion: '17', mutationId: 'm5b' })),
  plan('view-advance', commands.planViewAdvance({ existing, resourceType: 'task', resourceId: TASK, scopeId: SCOPE, channelId: CHANNEL, activityVersion: '20', mutationId: 'm6' })),
];

const body = (over = {}) => ({ contract: 'app-data-v5', app_slug: 'ambulando', manifest_version: String(artefact.manifest_version), manifest_sha256: artefact.checksum, ready: true,
  tables: [{ name: 'resource_view_states', profile: 'MR', key_scope: 'actor', policy_mode: 'owner_only', binding: { state: 'active', verified: true } }],
  limits: { snapshot: { max_rows: 2000, max_bytes: 8000000 }, batch: { max_ops: 100 } }, features: ['atomic_batch'], ...over });
const unverified = body({ tables: [{ name: 'resource_view_states', key_scope: 'actor', policy_mode: 'owner_only', binding: { state: 'active', verified: false } }] });
const inactive = body({ tables: [{ name: 'resource_view_states', key_scope: 'actor', policy_mode: 'owner_only', binding: { state: 'pending', verified: true } }] });
const cases = [
  ['ready', 200, body()], ['sha-mismatch', 200, body({ manifest_sha256: 'f'.repeat(64) })], ['version-mismatch', 200, body({ manifest_version: '2' })], ['app-mismatch', 200, body({ app_slug: 'other' })],
  ['not-ready', 200, body({ ready: false })], ['unverified', 200, unverified], ['inactive', 200, inactive], ['table-missing', 200, body({ tables: [] })],
  ['not-installed', 404, { code: 'not_installed' }], ['unavailable', 404, { code: 'unavailable' }], ['neutral-bare-404', 404, {}],
  ['503-unavailable', 503, { code: 'app_data_unavailable' }], ['503-not-configured', 503, { code: 'app_data_not_configured' }], ['503-bad-config', 503, { code: 'app_data_bad_config' }],
  ['500', 500, {}], ['401', 401, { code: 'unauthorized' }],
];
const capabilities = cases.flatMap(([name, status, resp]) => [false, true].map(everGeneric => {
  const parsed = parseCapabilitiesResponse(status, resp);
  const verdict = routeFromCapabilities(parsed, { artefact, family: 'resource_view_state', everGeneric });
  return { name, status, body: resp, everGeneric, route: verdict.route, reason: verdict.reason };
}));
const held = ['personal_pin', 'scope_order', 'feed_subscription', 'feed_item_state'].map(family => ({ family, ...routeFromCapabilities(parseCapabilitiesResponse(200, body()), { artefact, family }) }));

writeFileSync(join(out, 'app-data-release-v5.2.json'), JSON.stringify(artefact, null, 2) + '\n');
writeFileSync(join(out, 'app-data-parity-v2.json'), JSON.stringify({ workspace: WS, actor: ACTOR, app: APP, checksum: artefact.checksum, codec, derived, requests, queries, sync, batch, read,
  capabilitiesRequest: capabilitiesRequest(ctx), plans, capabilities, held }, null, 2) + '\n');
