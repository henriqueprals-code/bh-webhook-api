-- Apply with a short lock timeout: a busy operation should retry this deployment.
set lock_timeout = '5s';
alter table public.bryx_meta_purchase_setups
  add column active boolean not null default true,
  add column deactivated_at timestamptz,
  add column legacy_history boolean not null default false;
create unique index bryx_meta_purchase_one_legacy_history
  on public.bryx_meta_purchase_setups(user_id) where legacy_history;

-- Existing deliveries remain untouched, including accepted and review events.
CREATE OR REPLACE FUNCTION public.bryx_prepare_subscriber_purchase(p_slug text, p_order_code text, p_ad_id text DEFAULT NULL::text, p_page_id text DEFAULT NULL::text, p_account_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  order_table text;
  tenant uuid;
  tracked record;
  purchase_setup record;
  order_total numeric;
  order_commission numeric;
  event_value numeric;
  root_code text;
  purchase_id text;
  settings jsonb;
  selected_accounts jsonb;
  capi_token text;
begin
  if p_slug is null or p_slug !~ '^[a-z][a-z0-9_]{0,39}$'
     or p_order_code is null
     or not exists (select 1 from public.bryx_operations where slug = p_slug) then
    return null;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('bryx-logzz:' || p_slug, 0));
  select m.user_id into tenant
  from public.bryx_memberships m
  where m.operation_slug = p_slug and m.active
    and (select count(*) from public.bryx_memberships where operation_slug = p_slug) = 1;
  if tenant is null then return null; end if;
  perform pg_advisory_xact_lock(hashtextextended('bryx-meta-setup:' || tenant::text,0));

  select l.completed_at, a.ad_id, a.click_id into tracked
  from public.bryx_connect_order_links l
  join public.bryx_connect_checkouts c
    on c.user_id = l.user_id and c.id = l.checkout_id and c.discarded_at is null
  join public.bryx_connect_origins a
    on a.user_id = c.user_id and a.id = c.origin_id and a.lead_id = c.lead_id
  join public.bryx_connect_leads lead on lead.user_id = c.user_id and lead.id = c.lead_id
  join public.bryx_connect_connections conn
    on conn.user_id = lead.user_id and conn.id = lead.connection_id and conn.deleted_at is null
  where l.user_id = tenant and l.order_code = p_order_code
    and l.attribution_status = 'linked' and l.replaced_by_order is null
    and l.completed_at between now() - interval '7 days' and now()
    and a.ad_id ~ '^[0-9]{5,24}$' and nullif(btrim(a.click_id), '') is not null;
  if not found then return null; end if;

  order_table := case when p_slug = 'master' then 'orders' else 'orders_' || p_slug end;
  if to_regclass('public.' || order_table) is null then return null; end if;
  execute format(
    'select total, commission from public.%I where id = $1 and lower(btrim(status)) = ''completo'' %s',
    order_table, case when p_slug = 'master' then
      'and user_id::text = ''516f255c-5b2a-4706-a0a9-d662c59c19b0''' else '' end
  ) into order_total, order_commission using p_order_code;
  if order_total is null or order_total <= 0 or order_total >= 'Infinity'::numeric then
    return null;
  end if;

  with recursive lineage as (
    select l.order_code, l.replaces_order, l.is_recreated
    from public.bryx_connect_order_links l where l.user_id = tenant and l.order_code = p_order_code
    union
    select prior.order_code, prior.replaces_order, prior.is_recreated
    from lineage current_link
    join public.bryx_connect_order_links prior
      on prior.user_id = tenant and prior.order_code = current_link.replaces_order
      and prior.replaced_by_order = current_link.order_code
  )
  select order_code into root_code
  from lineage where replaces_order is null and not coalesce(is_recreated, false);

  if root_code is null or exists (
    select 1 from public.bryx_meta_purchase_deliveries d
    where d.user_id = tenant and d.root_order_code = root_code and (d.state <> 'review' or d.reason is distinct from 'commission_missing')
  ) then return null; end if;

  select value into settings from public.bh_settings where key = p_slug || '_meta_accounts';
  if jsonb_typeof(settings) = 'string' then settings := (settings #>> '{}')::jsonb; end if;
  if jsonb_typeof(settings) is distinct from 'array' then return null; end if;

  if p_ad_id is null and p_page_id is null and p_account_id is null then
    select jsonb_agg(distinct jsonb_build_object(
      'id', regexp_replace(a->>'id', '^act_', '', 'i'), 'token', a->>'token'
    )) into selected_accounts
    from jsonb_array_elements(settings) a
    where nullif(btrim(a->>'token'), '') is not null
      and exists (
        select 1 from public.bryx_meta_purchase_setups s
        where s.user_id = tenant and s.active and tracked.completed_at >= s.active_from
          and regexp_replace(a->>'id', '^act_', '', 'i') = any(s.account_ids)
      );
    if selected_accounts is null then return null; end if;
    return jsonb_build_object('ad_id', tracked.ad_id, 'event_time', floor(extract(epoch from tracked.completed_at))::bigint, 'accounts', selected_accounts);
  end if;

  if p_ad_id is distinct from tracked.ad_id or p_page_id is null or p_account_id is null
     or not exists (select 1 from jsonb_array_elements(settings) a
                    where regexp_replace(a->>'id', '^act_', '', 'i') = p_account_id
                    and nullif(btrim(a->>'token'), '') is not null) then return null; end if;

  select s.dataset_id, s.page_id, s.encrypted_token, s.value_mode into purchase_setup
  from public.bryx_meta_purchase_setups s
  where s.user_id = tenant and s.active and s.page_id = p_page_id and p_account_id = any(s.account_ids)
    and tracked.completed_at >= s.active_from
  for share;
  if not found then return null; end if;

  select extensions.pgp_sym_decrypt(decode(purchase_setup.encrypted_token, 'base64'), k.secret)
    into capi_token from bryx_purchase_private.encryption_key k where k.singleton;
  if nullif(btrim(capi_token), '') is null then return null; end if;

  purchase_id := 'bryx-purchase-' || case when p_slug = 'master' then '' else tenant::text || '-' end || root_code;
  event_value := case when purchase_setup.value_mode='total' then order_total
    when order_commission > 0 and order_commission < 'Infinity'::numeric then order_commission end;
  if not public.bryx_record_meta_purchase(tenant, root_code, p_order_code, purchase_id,
      purchase_setup.dataset_id, purchase_setup.page_id, purchase_setup.value_mode, event_value) then
    return null;
  end if;

  return jsonb_build_object(
    'event_id', purchase_id, 'event_time', floor(extract(epoch from tracked.completed_at))::bigint,
    'total', event_value, 'click_id', tracked.click_id,
    'dataset_id', purchase_setup.dataset_id, 'page_id', purchase_setup.page_id, 'token', capi_token
  );
end;
$function$
;

create or replace function public.bryx_meta_purchase_today(p_user uuid, p_master boolean)
returns jsonb language sql stable set search_path = '' as $$
  with rows as (
    select coalesce(d.page_id,s.page_id) as page_id,
      coalesce(d.dataset_id,s.dataset_id) as dataset_id,
      count(*) filter(where d.state='accepted') as accepted,
      count(*) filter(where d.state='review') as review,
      count(*) filter(where d.state='sending') as sending,
      count(*) filter(where d.reason='commission_missing') as waiting
    from public.bryx_meta_purchase_deliveries d
    left join public.bryx_meta_purchase_setups s on s.user_id=d.user_id
      and s.legacy_history and d.page_id is null and d.dataset_id is null
    where d.user_id=p_user
      and d.claimed_at >= date_trunc('day', now() at time zone 'America/Sao_Paulo') at time zone 'America/Sao_Paulo'
    group by 1,2
  )
  select coalesce(jsonb_agg(to_jsonb(rows)),'[]'::jsonb) from rows;
$$;

-- A tenant-scoped update serializes with reservations made by the sender.
create function public.bryx_set_meta_purchase_active(p_user uuid,p_page text,p_dataset text,p_active boolean)
returns jsonb language plpgsql set search_path = '' as $$
declare result jsonb;
begin
  if p_active is null then return null; end if;
  perform pg_advisory_xact_lock(hashtextextended('bryx-meta-setup:' || p_user::text,0));
  update public.bryx_meta_purchase_setups s
    set active=p_active, deactivated_at=case when p_active then null else coalesce(s.deactivated_at,now()) end
  where s.user_id=p_user and s.page_id=p_page and s.dataset_id=p_dataset
  returning jsonb_build_object('page_id',s.page_id,'dataset_id',s.dataset_id,
    'active',s.active,'deactivated_at',s.deactivated_at) into result;
  return result;
end;
$$;
revoke all on function public.bryx_set_meta_purchase_active(uuid,text,text,boolean) from public,anon,authenticated;
grant execute on function public.bryx_set_meta_purchase_active(uuid,text,text,boolean) to service_role;
revoke all on function public.bryx_prepare_subscriber_purchase(text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.bryx_prepare_subscriber_purchase(text,text,text,text,text) to service_role;
revoke all on function public.bryx_claim_master_purchase(text,timestamptz) from public,anon,authenticated;
grant execute on function public.bryx_claim_master_purchase(text,timestamptz) to service_role;
revoke all on function public.bryx_meta_purchase_today(uuid,boolean) from public,anon,authenticated;
grant execute on function public.bryx_meta_purchase_today(uuid,boolean) to service_role;
