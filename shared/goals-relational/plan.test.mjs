import {test} from 'node:test';import assert from 'node:assert/strict';import {readFileSync} from 'node:fs';
import {sealPlan,verifyPlan,sourceManifest} from './plan.mjs';import {digest} from './model.mjs';import {TABLES} from './wire.mjs';
const id='11111111-1111-4111-8111-111111111111';
function input(){const b=readFileSync(new URL('../../docs/fixtures/goals/android-written-v1.json',import.meta.url));return {inventory:{complete:true,grants:[],entries:[{bytes_base64:b.toString('base64'),source:{workspace_id:id,channel_id:id,owner_npub:'npub1fixture',file_id:id,version_id:id,file_revision:1,sha256:digest(b),size_bytes:b.length},versions:[{id,sha256_hex:digest(b)}]}]},staged:{tables:Object.fromEntries(TABLES.map(t=>[t,[]]))},schema:'app_fixture',actor:'npub1fixture',timestamp:'2026-11-27T00:00:00Z',authority:{mode:'staging',revision:'1'},fence:{active:true,revision:'2'}};}
test('sealed actual batches survive restart and reject tampering/changed mapper',()=>{const p=sealPlan(input());assert.deepEqual(p,sealPlan(input()));assert.equal(verifyPlan(p,p.sha256),p);assert.throws(()=>verifyPlan({...p,timestamp:'changed'},p.sha256),/digest/);});
test('source fence required before actual import plan; unchanged post-fence manifest deterministic',()=>{const i=input();i.fence.active=false;assert.throws(()=>sealPlan(i),/Fence/);assert.deepEqual(sourceManifest(input().inventory).manifest,sourceManifest(input().inventory).manifest);});
test('a changed head reconciles existing staged UUID with parent CAS and new immutable history/provenance',()=>{const i=input(),first=sealPlan(i);for(const op of first.batches[0].operations)i.staged.tables[op.table].push({...op.data,id:op.id,workspace_id:id,channel_id:id,revision:'1'});
 const entry=i.inventory.entries[0],g=JSON.parse(Buffer.from(entry.bytes_base64,'base64'));g.name='Changed before final fence';const bytes=Buffer.from(JSON.stringify(g));entry.bytes_base64=bytes.toString('base64');entry.source={...entry.source,version_id:'22222222-2222-4222-8222-222222222222',file_revision:2,sha256:digest(bytes),size_bytes:bytes.length};
 const p=sealPlan(i),ops=p.batches[0].operations;assert.equal(ops[0].kind,'update');assert.equal(ops[0].expected_revision,1);assert.equal(ops[0].id,id);assert.ok(ops.some(o=>o.table==='goal_history'&&o.id.endsWith(':v:2')));assert.ok(ops.some(o=>o.table==='goal_imports'));});
test('reconciliation cannot overwrite a staged tombstone',()=>{
 const i=input();
 i.staged.tables.goals.push({id,tombstoned_at:i.timestamp,revision:2});
 assert.throws(()=>sealPlan(i),/Deleted staged goal/);
});
