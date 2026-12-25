import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {PGlite} from '@electric-sql/pglite';

const master='1d99a8d4-5475-42f7-ad37-8560b2a50002';
const sub='00000000-0000-0000-0000-000000000002';
const connection='00000000-0000-0000-0000-000000000003';
const lead='00000000-0000-0000-0000-000000000004';
const origin='00000000-0000-0000-0000-000000000005';
const checkout='00000000-0000-0000-0000-000000000006';
let db;
async function prepare(slug='master',code='order',ad=null,page=null,account=null){
 const {rows}=await db.query('select bryx_prepare_subscriber_purchase($1,$2,$3,$4,$5) as value',[slug,code,ad,page,account]);
 return rows[0].value;
}
async function seed(slug='master',code='order'){
 const tenant=slug==='master'?master:sub;
 await db.query('insert into bryx_operations values($1) on conflict do nothing',[slug]);
 await db.query('insert into bryx_memberships values($1,$2,true)',[tenant,slug]);
 await db.query('insert into bryx_connect_connections values($1,$2,null)',[tenant,connection]);
 await db.query('insert into bryx_connect_leads values($1,$2,$3)',[tenant,lead,connection]);
 await db.query("insert into bryx_connect_origins values($1,$2,$3,'123456789','test-click')",[tenant,origin,lead]);
 await db.query('insert into bryx_connect_checkouts values($1,$2,$3,$4,null)',[tenant,checkout,origin,lead]);
 await db.query("insert into bryx_connect_order_links values($1,$2,$3,now()-interval '1 hour','linked',null,null,false)",[tenant,code,checkout]);
 if(slug==='master')await db.query("insert into orders values($1,'516f255c-5b2a-4706-a0a9-d662c59c19b0','Completo',139.99,72.97)",[code]);
 else await db.query("insert into orders_subscriber values($1,'Completo',139.99,72.97)",[code]);
 await db.query("insert into bh_settings values($1,'[{\"id\":\"act_234884279508191\",\"token\":\"test-query-token\"}]')",[slug+'_meta_accounts']);
 await db.query("insert into bryx_meta_purchase_setups(user_id,page_id,page_name,dataset_id,account_ids,encrypted_token,active_from,value_mode) values($1,'1500276963172704','Vitrine','1193959326311769',ARRAY['234884279508191'],encode(convert_to('test-capi-token','UTF8'),'base64'),now()-interval '1 day','total')",[tenant]);
}
async function claim(slug='master',code='order',page='1500276963172704',account='234884279508191'){
 return prepare(slug,code,'123456789',page,account);
}
await test('purchase routing SQL executes in PostgreSQL',async t=>{
 db=new PGlite();
 await db.exec(await readFile(new URL('./fixtures.sql',import.meta.url),'utf8'));
 await db.exec(await readFile(new URL('../supabase/migrations/20261225215729_meta_purchase_dynamic_routing.sql',import.meta.url),'utf8'));
 await db.exec(await readFile(new URL('../supabase/migrations/20261225220010_retire_fixed_master_purchase.sql',import.meta.url),'utf8'));
 await seed();
 await seed('subscriber');
 async function scenario(name,fn){await t.test(name,async()=>{await db.exec('begin');try{await fn();}finally{await db.exec('rollback');}});}
 await scenario('Master resolves the configured dataset and preserves its event ID',async()=>{
  const candidate=await prepare();assert.equal(candidate.ad_id,'123456789');assert.equal(candidate.accounts.length,1);
  const p=await claim();assert.equal(p.dataset_id,'1193959326311769');assert.equal(p.page_id,'1500276963172704');
  assert.equal(p.event_id,'bryx-purchase-order');assert.equal(p.token,'test-capi-token');assert.equal(p.total,139.99);
  assert.equal(p.event_time,candidate.event_time);assert.equal(p.click_id,'test-click');
 });
 await scenario('Subscriber table without user_id keeps working and remains isolated',async()=>{
  const p=await claim('subscriber');assert.equal(p.event_id,'bryx-purchase-'+sub+'-order');
  assert.equal(await claim('other'),null);
 });
 await scenario('Inactive link blocks candidate lookup and final claim',async()=>{
  await prepare();await db.query('select bryx_set_meta_purchase_active($1,$2,$3,false)',[master,'1500276963172704','1193959326311769']);
  assert.equal(await prepare(),null);assert.equal(await claim(),null);
  assert.ok(await prepare('subscriber'));
 });
 await scenario('Wrong tenant cannot deactivate another tenant link',async()=>{
  const r=await db.query('select bryx_set_meta_purchase_active($1,$2,$3,false) value',[sub,'999999','1193959326311769']);
  assert.equal(r.rows[0].value,null);assert.ok(await prepare());
 });
 await scenario('Reactivation allows new claims without erasing deliveries',async()=>{
  await claim();await db.exec("update bryx_meta_purchase_deliveries set state='accepted'");
  await db.query('select bryx_set_meta_purchase_active($1,$2,$3,false)',[master,'1500276963172704','1193959326311769']);
  await db.query('select bryx_set_meta_purchase_active($1,$2,$3,true)',[master,'1500276963172704','1193959326311769']);
  assert.equal(await claim(),null);assert.equal((await db.query('select count(*)::int n from bryx_meta_purchase_deliveries')).rows[0].n,1);
 });
 for(const state of ['sending','accepted','review'])await scenario(state+' delivery cannot be duplicated',async()=>{
  await claim();await db.query("update bryx_meta_purchase_deliveries set state=$1,reason='meta_rejected'",[state]);
  assert.equal(await prepare(),null);assert.equal(await claim(),null);
 });
 await scenario('Commission missing waits and resumes with the same event ID',async()=>{
  await db.exec("update bryx_meta_purchase_setups set value_mode='commission';update orders set commission=0");
  assert.equal(await claim(),null);
  assert.equal((await db.query('select reason from bryx_meta_purchase_deliveries')).rows[0].reason,'commission_missing');
  await db.exec('update orders set commission=72.97');const p=await claim();assert.equal(p.total,72.97);assert.equal(p.event_id,'bryx-purchase-order');
 });
 await scenario('Unknown ad, page and account fail closed',async()=>{
  assert.equal(await claim('master','order','999999'),null);
  assert.equal(await claim('master','order','1500276963172704','999999'),null);
  assert.equal(await prepare('master','order','999999','1500276963172704','234884279508191'),null);
 });
 for(const [name,sql] of [
  ['incomplete order',"update orders set status='Agendado'"],
  ['legacy owner mismatch',"update orders set user_id='00000000-0000-0000-0000-000000000099'"],
  ['discarded checkout',"update bryx_connect_checkouts set discarded_at=now()"],
  ['deleted connection',"update bryx_connect_connections set deleted_at=now()"],
  ['expired event',"update bryx_connect_order_links set completed_at=now()-interval '8 days'"],
  ['future event',"update bryx_connect_order_links set completed_at=now()+interval '1 day'"],
  ['event before activation',"update bryx_meta_purchase_setups set active_from=now()"],
  ['invalid value',"update orders set total='Infinity'"],
  ['missing click',"update bryx_connect_origins set click_id=''"],
  ['unlinked order',"update bryx_connect_order_links set attribution_status='review'"],
 ])await scenario(name+' blocks sending',async()=>{await db.exec(sql);assert.equal(await claim(),null);});
 await scenario('Confirmed replacement uses root event ID and current order',async()=>{
  await db.exec("insert into bryx_connect_order_links select user_id,'root',checkout_id,completed_at,'linked','order',null,false from bryx_connect_order_links where user_id='"+master+"';update bryx_connect_order_links set replaces_order='root',is_recreated=true where order_code='order' and user_id='"+master+"'");
  assert.equal((await claim()).event_id,'bryx-purchase-root');
 });
 await scenario('Unconfirmed recreation is excluded',async()=>{
  await db.exec("update bryx_connect_order_links set replaces_order='unknown',is_recreated=true");assert.equal(await claim(),null);
 });
 await scenario('Legacy caller cannot reserve events for a fixed destination',async()=>{
  assert.equal((await db.query("select bryx_claim_master_purchase('order',now()) v")).rows[0].v,null);
 });
 await scenario('Today counts retain legacy history and dynamic destination',async()=>{
  await claim();await db.exec("update bryx_meta_purchase_deliveries set state='accepted';insert into bryx_meta_purchase_setups(user_id,page_id,dataset_id,legacy_history,active) values('"+master+"','1195511893652701','1367197798491297',true,false);insert into bryx_meta_purchase_deliveries(user_id,root_order_code,event_id,state) values('"+master+"','old','old','accepted')");
  const r=(await db.query('select bryx_meta_purchase_today($1,true) v',[master])).rows[0].v;
  assert.equal(r.length,2);assert.equal(r.find(x=>x.page_id==='1195511893652701').accepted,1);
 });
 await scenario('Sender and active-change RPCs are server-only',async()=>{
  for(const role of ['anon','authenticated'])for(const fn of ['bryx_prepare_subscriber_purchase(text,text,text,text,text)','bryx_set_meta_purchase_active(uuid,text,text,boolean)','bryx_claim_master_purchase(text,timestamptz)']){
   const r=await db.query('select has_function_privilege($1,$2,\'EXECUTE\') v',[role,fn]);assert.equal(r.rows[0].v,false);
  }
 });
 await db.close();
});
