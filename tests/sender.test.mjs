import {test} from 'node:test';
import assert from 'node:assert/strict';
import {sendMetaPurchase,sendSubscriberPurchase} from '../lib/meta-purchase.js';

const env={BRYX_META_PURCHASE_ENABLED:'true',BRYX_META_PURCHASE_START_AT:'2026-01-01T00:00:00Z'};
const eventTime=Math.floor(Date.now()/1000)-300;
const candidate={ad_id:'123456789',event_time:eventTime,accounts:[{id:'234884279508191',token:'test-query-token'}]};
const purchase={event_id:'bryx-purchase-order',event_time:eventTime,total:139.99,click_id:'test-original-click',
 dataset_id:'1193959326311769',page_id:'1500276963172704',token:'test-purchase-token'};
const ad={id:candidate.ad_id,account_id:'234884279508191',creative:{object_story_spec:{page_id:'1500276963172704'},effective_object_story_id:'1500276963172704_12345'}};
async function scenario(options={},runner=sendMetaPurchase){
 const calls=[],requests=[];const saved=globalThis.fetch;
 const call=async(path,method,body)=>{
  calls.push({path,method,body});
  if(path==='rpc/bryx_prepare_subscriber_purchase')return body.p_ad_id?(options.purchase===undefined?purchase:options.purchase):(options.candidate===undefined?candidate:options.candidate);
 };
 globalThis.fetch=async(url,init)=>{
  requests.push({url,init});
  if(String(url).includes('/events')){
   if(options.timeout)throw Error('test timeout');
   return Response.json(options.response??{events_received:1},{status:options.status??200});
  }
  return Response.json(options.ad??ad,{status:options.adStatus??200});
 };
 try{await runner(call,'order',options.env??env);}finally{globalThis.fetch=saved;}
 return {calls,requests};
}
await test('Master uses the verified page and its server-side token',async()=>{
 const {calls,requests}=await scenario();assert.equal(requests.length,2);
 assert.equal(calls[0].body.p_slug,'master');assert.equal(calls[1].body.p_page_id,purchase.page_id);
 assert.equal(calls[1].body.p_account_id,'234884279508191');
 assert.equal(requests[0].init.headers.Authorization,'Bearer test-query-token');
 assert.ok(requests[1].url.endsWith('/1193959326311769/events'));
 assert.equal(requests[1].init.headers.Authorization,'Bearer test-purchase-token');
 const event=JSON.parse(requests[1].init.body).data[0];
 assert.equal(event.event_id,purchase.event_id);assert.equal(event.event_time,purchase.event_time);
 assert.equal(event.user_data.ctwa_clid,purchase.click_id);assert.equal(event.user_data.page_id,purchase.page_id);
 assert.equal(event.custom_data.value,139.99);assert.equal(calls[2].body.state,'accepted');
});
await test('Master no longer requires the obsolete environment CAPI token',async()=>{
 assert.equal((await scenario()).requests.length,2);
});
for(const config of [{BRYX_META_PURCHASE_ENABLED:'false'},{...env,BRYX_META_PURCHASE_START_AT:'bad'},
 {...env,BRYX_META_PURCHASE_START_AT:'2099-01-01T00:00:00Z'}])await test('Disabled or invalid start configuration makes no outgoing call',async()=>{
 assert.equal((await scenario({env:config})).requests.length,0);
});
await test('Original Master start threshold is preserved',async()=>{
 assert.equal((await scenario({candidate:{...candidate,event_time:1}})).requests.length,0);
});
await test('Already accepted, inactive or ineligible candidate makes no call',async()=>{
 assert.equal((await scenario({candidate:null})).requests.length,0);
});
await test('Deactivation during ad lookup prevents Purchase reservation',async()=>{
 const {requests}=await scenario({purchase:null});assert.equal(requests.length,1);
});
await test('Wrong ad account prevents Purchase',async()=>{
 assert.equal((await scenario({ad:{...ad,account_id:'999999'}})).requests.length,1);
});
await test('Conflicting story and declared page prevents Purchase',async()=>{
 const bad={...ad,creative:{...ad.creative,object_story_spec:{page_id:'999999'}}};
 assert.equal((await scenario({ad:bad})).requests.length,1);
});
await test('Unconfirmed receipt stays in review and is never retried by sender',async()=>{
 const {calls,requests}=await scenario({timeout:true});assert.equal(requests.length,2);
 assert.equal(calls.at(-1).body.state,'review');assert.equal(calls.at(-1).body.reason,'receipt_unconfirmed');
});
await test('HTTP 200 without events_received=1 is not accepted',async()=>{
 assert.equal((await scenario({response:{events_received:0}})).calls.at(-1).body.state,'review');
});
await test('Subscriber shares routing without using the Master switch',async()=>{
 const {calls,requests}=await scenario({},(call,code)=>sendSubscriberPurchase(call,'subscriber',code));
 assert.equal(calls[0].body.p_slug,'subscriber');assert.equal(requests.length,2);
});
await test('Subscribers cannot invoke Master through the subscriber entry point',async()=>{
 assert.equal((await scenario({},(call,code)=>sendSubscriberPurchase(call,'master',code))).calls.length,0);
});
