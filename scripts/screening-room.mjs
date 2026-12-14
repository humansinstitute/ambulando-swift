#!/usr/bin/env bun
// Project submissions use the existing private File and immutable version APIs.
import { homedir } from 'node:os';
import { join } from 'node:path';
import { parseArgs } from 'node:util';

const schema = 'ambulando.screening.v1';
const mime = 'application/json';
const suffix = '.screening.json';
const maxBytes = 256 * 1024;
function check(ok, message) { if (!ok) throw new Error(message); }
function uuid(value, label) {
  check(typeof value === 'string' && /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(value), 'Invalid ' + label);
  return value.toLowerCase();
}
function text(value, length, required = false) {
  if (!required && value === undefined) return '';
  check(typeof value === 'string' && value.trim().length <= length && (!required || value.trim()),
    'Expected ' + (required ? 'nonempty ' : '') + 'text up to ' + length + ' characters');
  return value.trim();
}
function fields(value, keys) {
  check(value && typeof value === 'object' && !Array.isArray(value) && Object.keys(value).every(k => keys.includes(k)),
    'Expected only these fields: ' + keys.join(', '));
}
export async function submit(client, options, input) {
  const workspace = uuid(options.workspace,'workspace'), channel = uuid(options.channel,'channel');
  async function read(id) {
    const { file } = await client.getFile(id);
    check(file?.id === id && file.workspace_id === workspace && file.channel_id === channel &&
      !file.deleted_at && !file.archived_at && file.record_state === 'active', 'Expected an active File in the selected channel: ' + id);
    return file;
  }
  fields(input, ['title','description','videos']);
  const title = text(input.title,120,true);
  const displayName = title.replace(/[\\/\x00-\x1f]/g,'-') + suffix;
  check(Buffer.byteLength(displayName) <= 255, 'Shorten the project title');
  check(Array.isArray(input.videos) && input.videos.length >= 1 && input.videos.length <= 32, 'Supply 1 to 32 videos');
  const project = {schema, workspace_id: workspace, channel_id: channel, title,
    description: text(input.description,1000), videos: []};
  let target, base;
  if (options.file !== undefined || options.base !== undefined) {
    target = uuid(options.file,'project File');
    base = uuid(options.base,'project version');
    const f = await read(target);
    check(f.content_type === mime && f.display_name.endsWith(suffix) && f.current_version_id === base, 'Wrong project or stale base');
    const previous = JSON.parse(Buffer.from(await client.readVersionBytes(target,base,{maxBytes})).toString());
    check(previous.schema === schema && previous.workspace_id === workspace && previous.channel_id === channel &&
      previous.title === title && Array.isArray(previous.videos), 'Expected the same project and title');
  }
  for (const item of input.videos) {
    fields(item,['file_id','version_id','title','note']);
    const id = uuid(item.file_id,'video File');
    check(!project.videos.some(v => v.file_id === id), 'Duplicate video File');
    const f = await read(id);
    check(f.content_type?.startsWith('video/'), 'Expected video File: ' + id);
    const pin = uuid(item.version_id === undefined ? f.current_version_id : item.version_id,'video version');
    const v = (await client.listVersions(id)).versions.find(row => row.id === pin);
    check(v?.file_id === id && v.workspace_id === workspace && v.content_type?.startsWith('video/'), 'Version does not belong to this video: ' + pin);
    project.videos.push({file_id:id, version_id:pin, title:text(item.title ?? f.display_name,120,true), note:text(item.note,500)});
  }
  const bytes = Buffer.from(JSON.stringify(project));
  check(bytes.length <= maxBytes, 'Project exceeds 256 KiB');
  if (options.preview) return project;
  const storage_object_id = await client.uploadObject({bytes, contentType:mime, fileName:displayName});
  let savedId = target;
  try {
    let version;
    if (target) {
      version = (await client.createVersion(target,{storage_object_id,base_version_id:base})).version.id;
    } else {
      const {file} = await client.createFile(channel,{storage_object_id,display_name:displayName,metadata:{screening_room:1}});
      savedId = uuid(file.id,'saved File');
      version = file.current_version_id;
    }
    const saved = await read(savedId);
    check(saved.current_version_id === version && saved.content_type === mime && saved.display_name.endsWith(suffix),
      'Project head changed or metadata mismatch');
    const back = await client.readVersionBytes(savedId,version,{maxBytes});
    check(bytes.equals(Buffer.from(back)), 'Saved project content mismatch');
    return {file_id:savedId,version_id:version,project};
  } catch (error) {
    throw new Error('Check channel history before retrying ' + (savedId || displayName) + '. ' + error.message);
  }
}
if (import.meta.main) {
  try {
    const {values,positionals} = parseArgs({allowPositionals:true,options:{
      ...Object.fromEntries(['workspace','channel','input','file','base','tower'].map(k => [k,{type:'string'}])),
      preview:{type:'boolean'},help:{type:'boolean'}
    }});
    if (values.help) {
      console.log('bun scripts/screening-room.mjs submit --workspace UUID --channel UUID --input project.json [--preview] [--file UUID --base UUID] [--tower ORIGIN]');
    } else {
      check(positionals.length === 1 && positionals[0] === 'submit' && values.input, 'See --help for submission syntax');
      const sol = process.env.AMBULANDO_SOL || join(homedir(),'code','ambulando','sol');
      const {brokerSigner,towerClient} = await import(join(sol,'scripts/html-artifact/tower.mjs'));
      const client = towerClient({baseUrl:values.tower || process.env.WINGMAN_TOWER_URL,
        workspaceId:uuid(values.workspace,'workspace'),sign:brokerSigner()});
      console.log(JSON.stringify(await submit(client,values,await Bun.file(values.input).json()),null,2));
    }
  } catch (e) { console.error(e.message); process.exitCode = 1; }
}
