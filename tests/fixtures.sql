create role anon;
create role authenticated;
create role service_role;
create function public.bryx_claim_master_purchase(p_order_code text,p_start_at timestamptz)
returns jsonb language sql as $$ select null::jsonb $$;
create schema extensions;
create schema bryx_purchase_private;
-- Test double only: production keeps its existing encrypted-token implementation.
create function extensions.pgp_sym_decrypt(value bytea,secret text) returns text
language sql as $$ select convert_from(value,'UTF8') $$;
create table bryx_purchase_private.encryption_key(singleton boolean,secret text);
insert into bryx_purchase_private.encryption_key values(true,'test-only');
create table bryx_operations(slug text primary key);
create table bryx_memberships(user_id uuid,operation_slug text,active boolean);
create table orders(id text primary key,user_id uuid,status text,total numeric,commission numeric);
create table orders_subscriber(id text primary key,status text,total numeric,commission numeric);
create table bryx_connect_order_links(user_id uuid,order_code text,checkout_id uuid,
 completed_at timestamptz,attribution_status text,replaced_by_order text,replaces_order text,is_recreated boolean);
create table bryx_connect_checkouts(user_id uuid,id uuid,origin_id uuid,lead_id uuid,discarded_at timestamptz);
create table bryx_connect_origins(user_id uuid,id uuid,lead_id uuid,ad_id text,click_id text);
create table bryx_connect_leads(user_id uuid,id uuid,connection_id uuid);
create table bryx_connect_connections(user_id uuid,id uuid,deleted_at timestamptz);
create table bh_settings(key text primary key,value jsonb);
create table bryx_meta_purchase_setups(user_id uuid,page_id text,page_name text,dataset_id text,
 account_ids text[],encrypted_token text,active_from timestamptz,value_mode text,
 primary key(user_id,page_id),unique(user_id,dataset_id));
create table bryx_meta_purchase_deliveries(user_id uuid,root_order_code text,order_code text,event_id text unique,
 state text,claimed_at timestamptz default now(),finished_at timestamptz,response_status integer,
 dataset_id text,page_id text,sent_value numeric,value_mode text,reason text,
 primary key(user_id,root_order_code));
create function public.bryx_record_meta_purchase(
 p_user_id uuid,p_root text,p_order text,p_event text,p_dataset text,p_page text,p_mode text,p_value numeric
) returns boolean language plpgsql set search_path='' as $$
begin
 if p_value is null and p_mode is distinct from 'commission' then return false; end if;
 insert into public.bryx_meta_purchase_deliveries as delivery
 (user_id,root_order_code,order_code,event_id,dataset_id,page_id,value_mode,sent_value,state,reason)
 values(p_user_id,p_root,p_order,p_event,p_dataset,p_page,p_mode,p_value,
 case when p_value is null then 'review' else 'sending' end,
 case when p_value is null then 'commission_missing' end)
 on conflict(user_id,root_order_code) do update set
 order_code=excluded.order_code,dataset_id=excluded.dataset_id,page_id=excluded.page_id,
 value_mode=excluded.value_mode,sent_value=excluded.sent_value,state=excluded.state,
 reason=excluded.reason,claimed_at=excluded.claimed_at
 where delivery.state='review' and delivery.reason='commission_missing' and excluded.state='sending';
 return found and p_value is not null;
end;
$$;
