import {test} from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFile} from 'node:fs/promises';
const source=await readFile(new URL('../supabase/functions/bryx-compras-meta/index.ts',import.meta.url),'utf8');
const user='00000000-0000-0000-0000-000000000001';
async function request(body,options={}){
 let handler;const calls=[];
 const context={Response,Request,URLSearchParams,AbortSignal,Intl,Date,Map,Set,JSON,Error,SyntaxError,
  Deno:{env:{get:key=>({SUPABASE_URL:'https://test.invalid',SUPABASE_SERVICE_ROLE_KEY:'test-server-key'})[key]},serve:fn=>{handler=fn;}},
  fetch:async(url,init)=>{
   const u=new URL(url);calls.push({url:u,init});
   if(u.pathname==='/auth/v1/user')return Response.json({id:user});
   if(u.pathname==='/rest/v1/bryx_memberships')return Response.json(options.inactive?[]:[{operation_slug:'master'}]);
   if(u.pathname.endsWith('/rpc/bryx_set_meta_purchase_active'))return Response.json(options.missing?null:{page_id:'1500276963172704',active:body.active});
   if(u.pathname.endsWith('/bryx_meta_purchase_setups'))return Response.json([{page_id:'1500276963172704',dataset_id:'1193959326311769',legacy_history:false}]);
   return Response.json([]);
  }};
 vm.runInNewContext(source,context);
 const result=await handler(new Request('https://test.invalid',{method:'POST',headers:{Authorization:'Bearer test-session'},body:JSON.stringify(body)}));
 return {status:result.status,body:await result.json(),calls};
}
const toggle={action:'active',page_id:'1500276963172704',dataset_id:'1193959326311769',active:false};
await test('Deactivate endpoint uses authenticated tenant, never caller user_id',async()=>{
 const r=await request({...toggle,user_id:'foreign-user'});assert.equal(r.status,200);
 const data=JSON.parse(r.calls.at(-1).init.body);assert.equal(data.p_user,user);assert.equal(data.p_active,false);
});
await test('Missing link cannot be modified',async()=>{assert.equal((await request(toggle,{missing:true})).status,404);});
await test('Inactive member cannot modify links',async()=>{assert.equal((await request(toggle,{inactive:true})).status,403);});
await test('Invalid status is rejected',async()=>{assert.equal((await request({...toggle,active:'false'})).status,400);});
await test('History remains scoped to tenant, page and dataset',async()=>{
 const r=await request({...toggle,action:'history'});assert.equal(r.status,200);
 const query=r.calls.at(-1).url.searchParams;assert.equal(query.get('user_id'),'eq.'+user);
 assert.equal(query.get('page_id'),'eq.1500276963172704');assert.equal(query.get('dataset_id'),'eq.1193959326311769');
});
await test('All-period history keeps older deliveries accessible',async()=>{
 const r=await request({...toggle,action:'history',days:0});assert.equal(r.status,200);
 assert.equal(r.calls.at(-1).url.searchParams.has('claimed_at'),false);
});
