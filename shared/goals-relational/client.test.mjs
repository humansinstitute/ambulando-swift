import {test} from 'node:test';import assert from 'node:assert/strict';import {readFileSync} from 'node:fs';
import {relationalClient} from './client.mjs';import * as lib from '../../scripts/goals-lib.mjs';
function fixture(onBatch){const f=JSON.parse(readFileSync(new URL('./current-rows-v1.json',import.meta.url))),sent=[];let pending=null;
 const request=async(method,path,body)=>{if(path.endsWith('/status'))return {version:1,authority:{mode:'active',revision:'1'}};
  if(path.endsWith('/query'))return {version:1,generation:'12',rows:f.tables[body.table],has_more:false,next_after:null};
  if(path.endsWith('/batch')){sent.push(body);onBatch?.(f,body);return {version:1,operation_id:body.operation_id};}throw new Error(path);};
 const client=relationalClient({request,legacyClient:{request:async()=>{throw new Error('No new target lookup expected');}},workspace:f.tables.goals[0].workspace_id,channel:f.tables.goals[0].channel_id,owner:'npub1namespace',app:'npub1app',actor:'npub1agent',pending:{load:async()=>pending,save:async p=>{pending=p;}}});return {client,sent,f};
}
test('agent edit preserves existing goal owner distinct from namespace owner and signer',async()=>{const x=fixture();const goal=x.f.tables.goals[0];await x.client.edit(goal.id,[{op:'set_name',expected:goal.name,value:'Agent edit'}]);
 assert.equal(x.sent.length,1);for(const op of x.sent[0].operations)if(op.data?.owner_npub)assert.equal(op.data.owner_npub,'npub1fixture');assert.equal(x.sent[0].operations[0].expected_revision,7);
});
test('agent creation uses manager-protected channel marker owner',async()=>{const x=fixture();await x.client.create(lib.create({name:'Created by agent',description:'Separate owner'}));
 assert.equal(x.sent[0].operations.find(o=>o.table==='goals').data.owner_npub,'npub1fixture');
});
test('creation refuses unknown normalized schema before any mutation',async()=>{const x=fixture();x.f.tables.goals_authority[0].schema_version='future-2';await assert.rejects(x.client.create(lib.create({name:'No write',description:'Unsupported schema'})),/Unsupported/);assert.equal(x.sent.length,0);});

const deleted='2026-12-19T00:00:00Z';
test('deleted goals are absent from lists, direct reads, edits and no-op edits',async()=>{
 const {client,f,sent}=fixture(), row=f.tables.goals[0];
 row.tombstoned_at=deleted;
 assert.deepEqual(await client.list(),[]);
 await assert.rejects(client.read(row.id),/unavailable/);
 for(const value of [row.name,'Restore'])await assert.rejects(client.edit(row.id,[{op:'set_name',expected:row.name,value}]),/unavailable/);
 assert.equal(sent.length,0);
});

test('a delete winning the source CAS prevents retry from restoring the goal',async()=>{
 const {client,f,sent}=fixture(({tables})=>{
  tables.goals[0].tombstoned_at=deleted;
  tables.goals[0].revision++;
  throw Object.assign(new Error('stale'),{code:'row_conflict'});
 });
 const row=f.tables.goals[0];
 await assert.rejects(client.edit(row.id,[{op:'set_name',expected:row.name,value:'Race'}]),/unavailable/);
 assert.equal(sent.length,1);
 assert.equal(sent[0].operations[0].expected_revision,7);
});

const linked=tree=>({...lib.create({name:'New',description:'Linked'}),goal_tree_v1:tree});
for(const key of ['parent_ids','predecessor_ids','checkpoint_goal_ids']){
 test(key+' guards the target and records its complete history in the source batch',async()=>{
  const {client,f,sent}=fixture(), row=f.tables.goals[0];
  await client.create(linked({[key]:key==='checkpoint_goal_ids'?{cp:row.id}:[row.id]}));
  assert.equal(sent.length,1);
  const ops=sent[0].operations;
  assert.equal(ops.filter(op=>op.table==='goals'&&op.kind==='insert').length,1);
  const guard=ops.find(op=>op.table==='goals'&&op.id===row.id);
  assert.equal(guard.kind,'update');
  assert.equal(guard.expected_revision,7);
  assert.deepEqual(Object.keys(guard.data).sort(),['updated_at','updated_by_npub']);
  const history=ops.filter(op=>op.data.goal_id===row.id);
  assert.equal(history.length,1+f.tables.goal_checkpoints.length+f.tables.goal_associations.length);
  assert.ok(history.every(op=>op.kind==='insert'&&op.data.content_revision===8));
  assert.equal(history.find(op=>op.table==='goal_history').data.extensions,row.extensions);
 });
}
test('shared endpoints are guarded once and a concurrent delete rejects the entire creation',async()=>{
 const {client,f,sent}=fixture(({tables},body)=>{
  const target=tables.goals[0];
  target.tombstoned_at=deleted;
  target.revision++;
  if(body.operations.some(op=>op.id===target.id&&op.expected_revision!==target.revision))
   throw Object.assign(new Error('stale target'),{code:'row_conflict'});
 });
 const id=f.tables.goals[0].id;
 await assert.rejects(client.create(linked({parent_ids:[id],predecessor_ids:[id]})),/stale target/);
 assert.equal(sent.length,1);
 assert.equal(sent[0].operations.filter(op=>op.id===id).length,1);
});
test('invalid endpoint or revision fails before submission',async()=>{
 for(const patch of [{tombstoned_at:deleted},{status:'archived'},{channel_id:'other'},{workspace_id:'other'},{revision:0},{revision:Number.MAX_SAFE_INTEGER}]){
  const {client,f,sent}=fixture(), row=f.tables.goals[0];
  Object.assign(row,patch);
  await assert.rejects(client.create(linked({parent_ids:[row.id]})),/unavailable|revision/);
  assert.equal(sent.length,0);
 }
});
