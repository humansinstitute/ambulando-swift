import {test} from 'node:test';import assert from 'node:assert/strict';import {readFileSync} from 'node:fs';import {canonical,digest,denormalize} from './model.mjs';
import {historyRows} from './wire.mjs';import {verifyArchive,repairPlan} from './recovery.mjs';
function archive(){const f=JSON.parse(readFileSync(new URL('./current-rows-v1.json',import.meta.url))),g=f.tables.goals[0],history=historyRows(f.tables);const r={goal:{...g,goal_id:g.id},checkpoints:f.tables.goal_checkpoints,associations:f.tables.goal_associations},bytes=denormalize(r);const value={format:'ambulando.goals.normalized-recovery',version:1,scope:{workspace_id:g.workspace_id,channel_id:g.channel_id,owner_npub:g.owner_npub},generation:'12',authority:{mode:'frozen',revision:'3'},entries:[{goal_id:g.id,revision:'7',sha256:digest(bytes),bytes_base64:bytes.toString('base64')}],snapshot:{tables:{...f.tables,...history}}};return {...value,sha256:digest(canonical(value))};}
test('SQL-native repair preserves stable IDs and appends new CAS history instead of enabling old Files',()=>{const a=archive(),id=a.entries[0].goal_id;const p=repairPlan(a,[{goal_id:id,revision:'7'}],{actor:'npub1fixture',timestamp:'2026-11-27T00:00:00Z'});assert.equal(p.body.operations[0].id,id);assert.equal(p.body.operations[0].expected_revision,7);assert.ok(p.body.operations.some(o=>o.table==='goal_history'&&o.id===`${id}:v:8`));assert.equal(p.body.staging,true);assert.deepEqual(p,repairPlan(a,[{goal_id:id,revision:'7'}],{actor:'npub1fixture',timestamp:'2026-11-27T00:00:00Z'}));});
test('incomplete or modified recovery archives refuse repair',()=>{const a=archive();assert.throws(()=>verifyArchive({...a,entries:[]}),/digest/);assert.throws(()=>repairPlan(a,[{goal_id:'missing',revision:'1'}],{}),/missing/);});
test('forward repair never restores a deleted goal or links to one',()=>{
 const {sha256,...a}=archive(), row=a.snapshot.tables.goals[0], entry=a.entries[0];
 const repair=()=>repairPlan({...a,sha256:digest(canonical(a))},[entry],{actor:'npub1fixture',timestamp:row.updated_at});
 row.tombstoned_at=row.updated_at;
 assert.throws(repair,/deleted/);
 row.tombstoned_at=null;
 const id='22222222-2222-4222-8222-222222222222';
 const target={...row,id,tombstoned_at:row.updated_at};
 a.snapshot.tables.goals.push(target);
 a.entries.push({...entry,goal_id:id});
 const saved=JSON.parse(Buffer.from(entry.bytes_base64,'base64'));
 const bytes=Buffer.from(JSON.stringify({...saved,goal_tree_v1:{parent_ids:[id]}}));
 entry.bytes_base64=bytes.toString('base64');
 entry.sha256=digest(bytes);
 assert.throws(repair,/unavailable/);
 target.tombstoned_at=null;
 assert.equal(repair().body.operations.find(op=>op.id===id).expected_revision,7);
});
