import { test, expect } from 'bun:test';
import { submit } from './screening-room.mjs';

function fixture() {
  const [workspace,channel,id,pin,older,target,head] = Array.from({length:7},()=>crypto.randomUUID());
  const movie = {id,workspace_id:workspace,channel_id:channel,current_version_id:pin,
    content_type:'video/mp4',record_state:'active',display_name:'Demo.mp4'};
  const project = {...movie,id:target,current_version_id:head,content_type:'application/json',display_name:'Demo.screening.json'};
  const input = {title:'Demo',videos:[{file_id:id}]};
  const options = {workspace,channel};
  const state = {writes:0};
  const client = {
    getFile:async key=>({file:key===id?movie:project}),
    listVersions:async()=>({versions:[pin,older].map(v=>({id:v,file_id:id,workspace_id:workspace,content_type:'video/mp4'}))}),
    uploadObject:async ({bytes})=>{state.writes++;state.body=bytes;return crypto.randomUUID()},
    createFile:async (dest,fields)=>{expect(dest).toBe(channel);expect(fields.display_name).toBe(project.display_name);return {file:project}},
    readVersionBytes:async()=>state.body,
    createVersion:async (key,fields)=>{
      expect(key).toBe(target);expect(fields.base_version_id).toBe(head);
      project.current_version_id=crypto.randomUUID();return {version:{id:project.current_version_id}};
    }
  };
  return {client,input,options,state,movie,older,target,head};
}
test('preview freezes current or explicitly selected historical cut without writing',async()=>{
  const {client,input,options,state,movie,older}=fixture();
  options.preview=true;
  expect((await submit(client,options,input)).videos[0].version_id).toBe(movie.current_version_id);
  input.videos[0].version_id=older;
  expect((await submit(client,options,input)).videos[0].version_id).toBe(older);
  expect(state.writes).toBe(0);
});
test('private project readback and guarded replacement retain identity',async()=>{
  const {client,input,options,state,target,head}=fixture();
  expect((await submit(client,options,input)).file_id).toBe(target);
  input.description='Revised';
  const result=await submit(client,{...options,file:target,base:head},input);
  expect(result.version_id).not.toBe(head);expect(result.file_id).toBe(target);
  await expect(submit(client,{...options,file:target,base:head},input)).rejects.toThrow('stale');
  expect(state.writes).toBe(2);
});
test('invalid references or fields never write',async()=>{
  for (const change of [
    x=>x.movie.channel_id=crypto.randomUUID(),x=>x.movie.workspace_id=crypto.randomUUID(),
    x=>x.movie.content_type='text/html',x=>x.movie.archived_at='today',
    x=>x.input.videos[0].version_id=crypto.randomUUID(),x=>x.input.videos[0].url='https://invalid.example',
    x=>x.input.videos.push(x.input.videos[0]),x=>x.input.videos=[],x=>x.input.videos[0].note='x'.repeat(501),
    x=>x.options.file=x.target,x=>x.input.title='   ',x=>x.input.description='x'.repeat(1001)
  ]) {
    const x=fixture();change(x);
    await expect(submit(x.client,x.options,x.input)).rejects.toThrow();expect(x.state.writes).toBe(0);
  }
});
test('divergent saved bytes are reported as uncertain, never retried',async()=>{
  const {client,input,options,state}=fixture();client.readVersionBytes=async()=>Buffer.from('{}');
  await expect(submit(client,options,input)).rejects.toThrow('before retrying');
  expect(state.writes).toBe(1);
});
