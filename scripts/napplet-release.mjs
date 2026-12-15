#!/usr/bin/env bun
// Check, list and publish private v3 napplet bundles through NStack's existing File and napplet routes.
// Publishing without --confirm only previews. No public link, bucket address or catalogue is created.
import { createHash } from 'node:crypto';
import { homedir } from 'node:os';
import { basename, join } from 'node:path';
import { parseArgs } from 'node:util';

function check(ok, message) { if (!ok) throw new Error(message); }
const uuid = (v, label) => { check(typeof v === 'string' && /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/.test(v), 'Invalid ' + label); return v; };
const npub = (v, label) => { check(typeof v === 'string' && /^npub1[02-9ac-hj-np-z]{58}$/.test(v), 'Invalid ' + label); return v; };

export function inspect(bytes) {
  check(bytes.byteLength <= 2 * 1024 * 1024, 'Bundle exceeds 2 MiB');
  const html = Buffer.from(bytes).toString('utf8');
  const found = [...html.matchAll(/<script\b[^>]*[\t\n\f\r ]id\s*=\s*["']wingman-napplet-manifest["'][^>]*>([\s\S]*?)<\/script\s*>/gi)];
  check(found.length === 1, 'Expected exactly one wingman-napplet-manifest');
  const manifest = JSON.parse(found[0][1]);
  check(manifest.version === 3 && manifest.runtime?.protocol === 3 && /^[a-z][a-z0-9_-]{0,63}$/.test(manifest.napplet_id), 'Expected a v3 manifest');
  check(!/(?:src|href)\s*=\s*["']?(?:https?:|\/\/)/i.test(html), 'Bundles load no external resources');
  return { napplet_id: manifest.napplet_id, bundle_version: manifest.bundle_version, min_host: manifest.runtime.min_host,
    capabilities: Object.keys(manifest.capabilities), collections: Object.keys(manifest.collections),
    size_bytes: bytes.byteLength, sha256_hex: createHash('sha256').update(bytes).digest('hex'), manifest };
}

export async function publish(client, o, bytes, summary) {
  const base = `/api/v4/flightdeck-pg/workspaces/${o.workspace}/apps/${o.app}/napplets/${summary.napplet_id}`;
  let current = null;
  try { current = (await client.request('GET', base)).installation; } catch (e) { if (e.status !== 404) throw e; }
  const plan = { napplet_id: summary.napplet_id, bundle_version: summary.bundle_version, sha256_hex: summary.sha256_hex,
    action: !current ? 'install' : current.removed ? 'reconnect-install' : 'release', installation_revision: current?.revision ?? 0,
    channel: o.channel, file: o.file ?? '(new private File)' };
  if (!o.confirm) return { preview: true, plan };
  uuid(o.channel, 'channel');
  if (current?.bundle) {
    check(o.file === current.bundle.file_id, 'Update the installed bundle File with --file and --base');
    check(!current.pending_release, 'Resolve the pending release before publishing');
  }
  if (!current || current.removed) {
    npub(o.requester, 'requester'); npub(o.publisher, 'publisher');
  }
  if (o.file) {
    const { file } = await client.getFile(uuid(o.file, 'bundle File'));
    check(file.workspace_id === o.workspace && file.channel_id === o.channel, 'Bundle File is outside the chosen channel');
    check(file.current_version_id === uuid(o.base, 'base version'), 'Bundle File changed. Read its current version first');
  } else check(!o.base, '--base requires --file');
  const fileName = o.name || `${summary.napplet_id}-${summary.bundle_version}.napplet.html`;
  const storage_object_id = await client.uploadObject({ bytes, contentType: 'text/html', fileName });
  let file, version;
  if (o.file) {
    check(o.base, 'Supply --base with the bundle File version you read');
    version = (await client.createVersion(uuid(o.file, 'bundle File'), { storage_object_id, base_version_id: uuid(o.base, 'base version') })).version.id;
    file = o.file;
  } else {
    const created = (await client.createFile(uuid(o.channel, 'channel'), { storage_object_id, display_name: fileName, metadata: { napplet_bundle: summary.napplet_id } })).file;
    file = created.id; version = created.current_version_id;
  }
  const back = await client.readVersionBytes(file, version, { maxBytes: 2 * 1024 * 1024 });
  check(Buffer.from(back).equals(Buffer.from(bytes)), `Bundle readback mismatch for File ${file}; inspect it before retrying`);
  const bundle = { file_id: file, file_version_id: version, sha256_hex: summary.sha256_hex };
  const result = !current || current.removed
    ? await client.request('PUT', base, { expected_revision: current?.revision ?? 0, requester_npub: npub(o.requester, 'requester'),
        publisher_npub: npub(o.publisher, 'publisher'), display_name: summary.manifest.title, bundle, manifest: summary.manifest })
    : await client.request('POST', `${base}/releases`, { expected_revision: current.revision, bundle, manifest: summary.manifest });
  const saved = (await client.request('GET', base)).installation;
  check(saved.revision === result.installation.revision, 'Installation changed during verification. Read back the active release');
  return { bundle, installation_revision: saved.revision,
    active: saved.bundle?.sha256_hex === summary.sha256_hex, pending_review: saved.pending_release?.bundle?.sha256_hex === summary.sha256_hex };
}

if (import.meta.main) {
  try {
    const { values, positionals } = parseArgs({ allowPositionals: true, options: {
      ...Object.fromEntries(['bundle', 'workspace', 'channel', 'app', 'requester', 'publisher', 'file', 'base', 'name', 'tower'].map(k => [k, { type: 'string' }])),
      confirm: { type: 'boolean' }, help: { type: 'boolean' } } });
    const command = positionals[0];
    if (values.help || !command) {
      console.log(`bun scripts/napplet-release.mjs check --bundle napplets/<id>/<id>.html
bun scripts/napplet-release.mjs list --workspace UUID --app NPUB [--tower ORIGIN]
bun scripts/napplet-release.mjs publish --bundle PATH --workspace UUID --app NPUB --channel UUID --requester NPUB --publisher NPUB [--file UUID --base UUID] [--confirm]`);
    } else {
      const summary = values.bundle ? inspect(new Uint8Array(await Bun.file(values.bundle).arrayBuffer())) : null;
      if (command === 'check') { check(summary, '--bundle required'); const { manifest, ...rest } = summary; console.log(JSON.stringify({ file: basename(values.bundle), ...rest }, null, 2)); }
      else {
        const sol = process.env.AMBULANDO_SOL || join(homedir(), 'code', 'ambulando', 'sol');
        const { brokerSigner, towerClient } = await import(join(sol, 'scripts/html-artifact/tower.mjs'));
        const client = towerClient({ baseUrl: values.tower || process.env.WINGMAN_TOWER_URL, workspaceId: uuid(values.workspace, 'workspace'), sign: brokerSigner() });
        npub(values.app, 'app');
        if (command === 'list') console.log(JSON.stringify(await client.request('GET', `/api/v4/flightdeck-pg/workspaces/${values.workspace}/apps/${values.app}/napplets?limit=100`), null, 2));
        else if (command === 'publish') { check(summary, '--bundle required'); console.log(JSON.stringify(await publish(client, values, new Uint8Array(await Bun.file(values.bundle).arrayBuffer()), summary), null, 2)); }
        else throw new Error('Unknown command ' + command);
      }
    }
  } catch (e) { console.error(e.message); process.exitCode = 1; }
}
