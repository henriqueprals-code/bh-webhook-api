-- BRYX Connect: limit tracking reads to leads with a link in the period.
-- Activation compared exact Master list/page/summary responses.
-- Additional regression migration verify_tracking_scope_all_operations compared
-- list/page/summary across all four active operations, two periods, pagination
-- and future-order status (36 exact comparisons), without changing records.
-- Apply:
BEGIN;
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='25s';
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
CREATE TEMP TABLE bryx_tracking_before ON COMMIT DROP AS
 SELECT m.user_id,
 public.bryx_connect_tracking_list(m.user_id,'2026-11-25','2026-12-01',NULL,'','',0) list_payload,
 public.bryx_connect_tracking_page(m.user_id,'2026-11-25','2026-12-01',NULL,'','',0,10) page_payload,
 public.bryx_connect_tracking_summary(m.user_id,'2026-11-25','2026-12-01',NULL,'','') summary_payload
 FROM public.bryx_memberships m WHERE m.active AND m.operation_slug='master';
CREATE OR REPLACE FUNCTION public.bryx_connect_tracking_list(p_user_id uuid, p_since date, p_until date, p_connection_id uuid DEFAULT NULL::uuid, p_search text DEFAULT ''::text, p_status text DEFAULT ''::text, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_slug text;v_table text;v_result jsonb;
BEGIN
 SELECT operation_slug INTO v_slug FROM public.bryx_memberships WHERE user_id=p_user_id AND active;
 IF v_slug IS NULL OR v_slug !~ '^[a-z][a-z0-9_]{0,39}$' OR (SELECT count(*) FROM public.bryx_memberships WHERE operation_slug=v_slug)<>1 THEN RAISE EXCEPTION 'Account unavailable' USING ERRCODE='42501';END IF;
 IF p_since IS NULL OR p_until IS NULL OR p_until<p_since OR p_until-p_since>365 OR p_offset NOT BETWEEN 0 AND 500000 OR length(COALESCE(p_search,''))>80 OR length(COALESCE(p_status,''))>80 THEN RAISE EXCEPTION 'Invalid filters' USING ERRCODE='22023';END IF;
 IF p_connection_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE id=p_connection_id AND user_id=p_user_id)THEN RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';END IF;
 v_table:=CASE WHEN v_slug='master' THEN 'orders' ELSE 'orders_'||v_slug END;
 EXECUTE format($q$
 WITH links AS MATERIALIZED(
 SELECT c.id,c.lead_id,c.created_at,c.product_name,c.offer_name,src.ad_id
 FROM public.bryx_connect_checkouts c LEFT JOIN public.bryx_connect_origins src ON src.id=c.origin_id AND src.user_id=$1 AND src.lead_id=c.lead_id
 WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.created_at >=($2::date::timestamp AT TIME ZONE 'America/Sao_Paulo') AND c.created_at <(($3::date+1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
 ), order_scope AS MATERIALIZED(
 SELECT ol.checkout_id,ol.order_code,o.customer,o.status,ol.first_received_at FROM public.bryx_connect_order_links ol
 LEFT JOIN public.%I o ON o.id=ol.order_code %s WHERE ol.user_id=$1 AND ol.attribution_status='linked'
 ), lead_scope AS MATERIALIZED(
 SELECT l.user_id,l.id,l.phone,l.connection_id,l.first_message_at
 FROM public.bryx_connect_leads l
 WHERE l.user_id=$1 AND EXISTS(SELECT 1 FROM links c WHERE c.lead_id=l.id)
), selected AS (
 SELECT l.id,l.phone,l.connection_id,cn.display_name connection_name,l.first_message_at,latest.created_at link_created_at,latest.product_name,latest.offer_name,latest.ad_id,
 recent.order_code,recent.status,recent.customer,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)checkout_count,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)order_count
 FROM lead_scope l JOIN public.bryx_connect_connections cn ON cn.id=l.connection_id AND cn.user_id=$1
 JOIN LATERAL(SELECT * FROM links c WHERE c.lead_id=l.id ORDER BY c.created_at DESC,c.id DESC LIMIT 1)latest ON true
 LEFT JOIN LATERAL(SELECT os.* FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id ORDER BY os.first_received_at DESC,os.order_code LIMIT 1)recent ON true
 WHERE l.user_id=$1 AND ($4 IS NULL OR l.connection_id=$4)
 AND (COALESCE($5,'')='' OR strpos(l.phone,regexp_replace($5,'[^0-9]','','g'))>0 AND regexp_replace($5,'[^0-9]','','g')<>''
 OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND (strpos(lower(COALESCE(os.customer,'')),lower($5))>0 OR strpos(lower(os.order_code),lower($5))>0)))
 AND (COALESCE($6,'')='' OR ($6='link_generated' AND recent.order_code IS NULL) OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND os.status=$6))
 ORDER BY latest.created_at DESC,l.id LIMIT 51 OFFSET $7
 )SELECT COALESCE(jsonb_agg(to_jsonb(s) ORDER BY link_created_at DESC,id),'[]'::jsonb) FROM selected s
 $q$,v_table,CASE WHEN v_slug='master' THEN 'AND o.user_id IN ($1::text,''516f255c-5b2a-4706-a0a9-d662c59c19b0'')' ELSE '' END)
 INTO v_result USING p_user_id,p_since,p_until,p_connection_id,p_search,p_status,p_offset;
 RETURN v_result;
END;$function$
;
CREATE OR REPLACE FUNCTION public.bryx_connect_tracking_page(p_user_id uuid, p_since date, p_until date, p_connection_id uuid DEFAULT NULL::uuid, p_search text DEFAULT ''::text, p_status text DEFAULT ''::text, p_offset integer DEFAULT 0, p_limit integer DEFAULT 10)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_slug text;v_table text;v_result jsonb;
BEGIN
 SELECT operation_slug INTO v_slug FROM public.bryx_memberships WHERE user_id=p_user_id AND active;
 IF v_slug IS NULL OR v_slug !~ '^[a-z][a-z0-9_]{0,39}$' OR (SELECT count(*) FROM public.bryx_memberships WHERE operation_slug=v_slug)<>1 THEN RAISE EXCEPTION 'Account unavailable' USING ERRCODE='42501';END IF;
 IF p_limit IS NULL OR p_limit NOT IN (10,30,50) THEN RAISE EXCEPTION 'Invalid page size' USING ERRCODE='22023';END IF;
 IF p_since IS NULL OR p_until IS NULL OR p_until<p_since OR p_until-p_since>365 OR p_offset NOT BETWEEN 0 AND 500000 OR length(COALESCE(p_search,''))>80 OR length(COALESCE(p_status,''))>80 THEN RAISE EXCEPTION 'Invalid filters' USING ERRCODE='22023';END IF;
 IF p_connection_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE id=p_connection_id AND user_id=p_user_id)THEN RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';END IF;
 v_table:=CASE WHEN v_slug='master' THEN 'orders' ELSE 'orders_'||v_slug END;
 EXECUTE format($q$
 WITH links AS MATERIALIZED(
 SELECT c.id,c.lead_id,c.created_at,c.product_name,c.offer_name,src.ad_id,
 (SELECT f.state FROM public.bryx_connect_future_orders f WHERE f.id=c.id AND f.user_id=$1) future_state,
 (SELECT f.customer FROM public.bryx_connect_future_orders f WHERE f.id=c.id AND f.user_id=$1) future_customer
 FROM public.bryx_connect_checkouts c LEFT JOIN public.bryx_connect_origins src ON src.id=c.origin_id AND src.user_id=$1 AND src.lead_id=c.lead_id
 WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.created_at >=($2::date::timestamp AT TIME ZONE 'America/Sao_Paulo') AND c.created_at <(($3::date+1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
 ), order_scope AS MATERIALIZED(
 SELECT ol.checkout_id,ol.order_code,o.customer,o.status,ol.first_received_at FROM public.bryx_connect_order_links ol
 LEFT JOIN public.%I o ON o.id=ol.order_code %s WHERE ol.user_id=$1 AND ol.attribution_status='linked'
 ), lead_scope AS MATERIALIZED(
 SELECT l.user_id,l.id,l.phone,l.connection_id,l.first_message_at
 FROM public.bryx_connect_leads l
 WHERE l.user_id=$1 AND EXISTS(SELECT 1 FROM links c WHERE c.lead_id=l.id)
), selected AS (
 SELECT l.id,l.phone,l.connection_id,cn.display_name connection_name,l.first_message_at,latest.created_at link_created_at,latest.product_name,latest.offer_name,latest.ad_id,
 recent.order_code,COALESCE(recent.status,CASE latest.future_state WHEN 'pending' THEN 'Pedido futuro' WHEN 'cancelled' THEN 'Cancelado' END) status,COALESCE(recent.customer,latest.future_customer) customer,latest.future_state,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)checkout_count,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)order_count
 FROM lead_scope l JOIN public.bryx_connect_connections cn ON cn.id=l.connection_id AND cn.user_id=$1
 JOIN LATERAL(SELECT * FROM links c WHERE c.lead_id=l.id ORDER BY c.created_at DESC,c.id DESC LIMIT 1)latest ON true
 LEFT JOIN LATERAL(SELECT os.* FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id ORDER BY os.first_received_at DESC,os.order_code LIMIT 1)recent ON true
 WHERE l.user_id=$1 AND ($4 IS NULL OR l.connection_id=$4)
 AND (COALESCE($5,'')='' OR strpos(l.phone,regexp_replace($5,'[^0-9]','','g'))>0 AND regexp_replace($5,'[^0-9]','','g')<>''
 OR strpos(lower(COALESCE(latest.future_customer,'')),lower($5))>0 OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND (strpos(lower(COALESCE(os.customer,'')),lower($5))>0 OR strpos(lower(os.order_code),lower($5))>0)))
 AND (COALESCE($6,'')='' OR ($6='link_generated' AND recent.order_code IS NULL AND latest.future_state IS NULL) OR ($6='Pedido futuro' AND latest.future_state='pending') OR ($6='Cancelado' AND latest.future_state='cancelled') OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND os.status=$6))

 ), page AS (SELECT * FROM selected ORDER BY link_created_at DESC,id LIMIT $8 OFFSET $7)
 SELECT jsonb_build_object('leads',COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY link_created_at DESC,id) FROM page s),'[]'::jsonb),'total',(SELECT count(*) FROM selected))
 $q$,v_table,CASE WHEN v_slug='master' THEN 'AND o.user_id IN ($1::text,''516f255c-5b2a-4706-a0a9-d662c59c19b0'')' ELSE '' END)
 INTO v_result USING p_user_id,p_since,p_until,p_connection_id,p_search,p_status,p_offset,p_limit;
 RETURN v_result;
END;$function$
;
CREATE OR REPLACE FUNCTION public.bryx_connect_tracking_summary(p_user_id uuid, p_since date, p_until date, p_connection_id uuid DEFAULT NULL::uuid, p_search text DEFAULT ''::text, p_status text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_slug text;v_table text;v_result jsonb;
BEGIN
 SELECT operation_slug INTO v_slug FROM public.bryx_memberships WHERE user_id=p_user_id AND active;
 IF v_slug IS NULL OR v_slug !~ '^[a-z][a-z0-9_]{0,39}$' OR (SELECT count(*) FROM public.bryx_memberships WHERE operation_slug=v_slug)<>1 THEN RAISE EXCEPTION 'Account unavailable' USING ERRCODE='42501';END IF;
 IF p_since IS NULL OR p_until IS NULL OR p_until<p_since OR p_until-p_since>365 OR length(COALESCE(p_search,''))>80 OR length(COALESCE(p_status,''))>80 THEN RAISE EXCEPTION 'Invalid filters' USING ERRCODE='22023';END IF;
 IF p_connection_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE id=p_connection_id AND user_id=p_user_id)THEN RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';END IF;
 v_table:=CASE WHEN v_slug='master' THEN 'orders' ELSE 'orders_'||v_slug END;
 EXECUTE format($q$
 WITH links AS MATERIALIZED(
 SELECT c.id,c.lead_id,c.created_at,c.product_name,c.offer_name,src.ad_id,
 (SELECT f.state FROM public.bryx_connect_future_orders f WHERE f.id=c.id AND f.user_id=$1) future_state,
 (SELECT f.customer FROM public.bryx_connect_future_orders f WHERE f.id=c.id AND f.user_id=$1) future_customer
 FROM public.bryx_connect_checkouts c LEFT JOIN public.bryx_connect_origins src ON src.id=c.origin_id AND src.user_id=$1 AND src.lead_id=c.lead_id
 WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.created_at >=($2::date::timestamp AT TIME ZONE 'America/Sao_Paulo') AND c.created_at <(($3::date+1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
 ), order_scope AS MATERIALIZED(
 SELECT ol.checkout_id,ol.order_code,o.customer,o.status,ol.first_received_at FROM public.bryx_connect_order_links ol
 LEFT JOIN public.%I o ON o.id=ol.order_code %s WHERE ol.user_id=$1 AND ol.attribution_status='linked'
 ), lead_scope AS MATERIALIZED(
 SELECT l.user_id,l.id,l.phone,l.connection_id,l.first_message_at
 FROM public.bryx_connect_leads l
 WHERE l.user_id=$1 AND EXISTS(SELECT 1 FROM links c WHERE c.lead_id=l.id)
), selected AS (
 SELECT l.id,l.phone,l.connection_id,cn.display_name connection_name,l.first_message_at,latest.created_at link_created_at,latest.product_name,latest.offer_name,latest.ad_id,
 recent.order_code,COALESCE(recent.status,CASE latest.future_state WHEN 'pending' THEN 'Pedido futuro' WHEN 'cancelled' THEN 'Cancelado' END) status,COALESCE(recent.customer,latest.future_customer) customer,latest.future_state,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)checkout_count,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)order_count
 FROM lead_scope l JOIN public.bryx_connect_connections cn ON cn.id=l.connection_id AND cn.user_id=$1
 JOIN LATERAL(SELECT * FROM links c WHERE c.lead_id=l.id ORDER BY c.created_at DESC,c.id DESC LIMIT 1)latest ON true
 LEFT JOIN LATERAL(SELECT os.* FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id ORDER BY os.first_received_at DESC,os.order_code LIMIT 1)recent ON true
 WHERE l.user_id=$1 AND ($4 IS NULL OR l.connection_id=$4)
 AND (COALESCE($5,'')='' OR strpos(l.phone,regexp_replace($5,'[^0-9]','','g'))>0 AND regexp_replace($5,'[^0-9]','','g')<>''
 OR strpos(lower(COALESCE(latest.future_customer,'')),lower($5))>0 OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND (strpos(lower(COALESCE(os.customer,'')),lower($5))>0 OR strpos(lower(os.order_code),lower($5))>0)))
 AND (COALESCE($6,'')='' OR ($6='link_generated' AND recent.order_code IS NULL AND latest.future_state IS NULL) OR ($6='Pedido futuro' AND latest.future_state='pending') OR ($6='Cancelado' AND latest.future_state='cancelled') OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND os.status=$6))

 ), cohort_orders AS MATERIALIZED (
 SELECT o.* FROM jsonb_to_recordset(public.bryx_connect_confirmations($1)) o(id text,status text,lead_id uuid,ad_id text,completed_at timestamptz,future boolean)
 JOIN selected l ON l.id=o.lead_id
 ), completed AS (SELECT * FROM cohort_orders WHERE lower(btrim(status))='completo')
 SELECT jsonb_build_object(
 'leads',(SELECT count(*) FROM selected),'identifiedLeads',(SELECT count(*) FROM selected WHERE ad_id IS NOT NULL),
 'scheduled',(SELECT count(*) FROM cohort_orders),'identifiedScheduled',(SELECT count(*) FROM cohort_orders WHERE ad_id IS NOT NULL),
 'completed',(SELECT count(*) FROM completed),'identifiedCompleted',(SELECT count(*) FROM completed WHERE ad_id IS NOT NULL),
 'leadsWithOrders',(SELECT count(DISTINCT lead_id) FROM cohort_orders),
 'unknownCompletionTimes',(SELECT count(*) FROM completed WHERE completed_at IS NULL),
 'unknownLeadTimes',(SELECT count(*) FROM selected WHERE first_message_at IS NULL))
 $q$,v_table,CASE WHEN v_slug='master' THEN 'AND o.user_id IN ($1::text,''516f255c-5b2a-4706-a0a9-d662c59c19b0'')' ELSE '' END)
 INTO v_result USING p_user_id,p_since,p_until,p_connection_id,p_search,p_status;
 RETURN v_result;
END;$function$
;
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM bryx_tracking_before b WHERE
 public.bryx_connect_tracking_list(b.user_id,'2026-11-25','2026-12-01',NULL,'','',0) IS DISTINCT FROM b.list_payload OR
 public.bryx_connect_tracking_page(b.user_id,'2026-11-25','2026-12-01',NULL,'','',0,10) IS DISTINCT FROM b.page_payload OR
 public.bryx_connect_tracking_summary(b.user_id,'2026-11-25','2026-12-01',NULL,'','') IS DISTINCT FROM b.summary_payload)
 THEN RAISE EXCEPTION 'Tracking query output changed';END IF;
END;$verify$;
COMMIT;

-- Rollback: execute only the following definitions without this comment block.
/*
CREATE OR REPLACE FUNCTION public.bryx_connect_tracking_list(p_user_id uuid, p_since date, p_until date, p_connection_id uuid DEFAULT NULL::uuid, p_search text DEFAULT ''::text, p_status text DEFAULT ''::text, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_slug text;v_table text;v_result jsonb;
BEGIN
 SELECT operation_slug INTO v_slug FROM public.bryx_memberships WHERE user_id=p_user_id AND active;
 IF v_slug IS NULL OR v_slug !~ '^[a-z][a-z0-9_]{0,39}$' OR (SELECT count(*) FROM public.bryx_memberships WHERE operation_slug=v_slug)<>1 THEN RAISE EXCEPTION 'Account unavailable' USING ERRCODE='42501';END IF;
 IF p_since IS NULL OR p_until IS NULL OR p_until<p_since OR p_until-p_since>365 OR p_offset NOT BETWEEN 0 AND 500000 OR length(COALESCE(p_search,''))>80 OR length(COALESCE(p_status,''))>80 THEN RAISE EXCEPTION 'Invalid filters' USING ERRCODE='22023';END IF;
 IF p_connection_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE id=p_connection_id AND user_id=p_user_id)THEN RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';END IF;
 v_table:=CASE WHEN v_slug='master' THEN 'orders' ELSE 'orders_'||v_slug END;
 EXECUTE format($q$
 WITH links AS MATERIALIZED(
 SELECT c.id,c.lead_id,c.created_at,c.product_name,c.offer_name,src.ad_id
 FROM public.bryx_connect_checkouts c LEFT JOIN public.bryx_connect_origins src ON src.id=c.origin_id AND src.user_id=$1 AND src.lead_id=c.lead_id
 WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.created_at >=($2::date::timestamp AT TIME ZONE 'America/Sao_Paulo') AND c.created_at <(($3::date+1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
 ), order_scope AS MATERIALIZED(
 SELECT ol.checkout_id,ol.order_code,o.customer,o.status,ol.first_received_at FROM public.bryx_connect_order_links ol
 LEFT JOIN public.%I o ON o.id=ol.order_code %s WHERE ol.user_id=$1 AND ol.attribution_status='linked'
 ), selected AS (
 SELECT l.id,l.phone,l.connection_id,cn.display_name connection_name,l.first_message_at,latest.created_at link_created_at,latest.product_name,latest.offer_name,latest.ad_id,
 recent.order_code,recent.status,recent.customer,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)checkout_count,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)order_count
 FROM public.bryx_connect_leads l JOIN public.bryx_connect_connections cn ON cn.id=l.connection_id AND cn.user_id=$1
 JOIN LATERAL(SELECT * FROM links c WHERE c.lead_id=l.id ORDER BY c.created_at DESC,c.id DESC LIMIT 1)latest ON true
 LEFT JOIN LATERAL(SELECT os.* FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id ORDER BY os.first_received_at DESC,os.order_code LIMIT 1)recent ON true
 WHERE l.user_id=$1 AND ($4 IS NULL OR l.connection_id=$4)
 AND (COALESCE($5,'')='' OR strpos(l.phone,regexp_replace($5,'[^0-9]','','g'))>0 AND regexp_replace($5,'[^0-9]','','g')<>''
 OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND (strpos(lower(COALESCE(os.customer,'')),lower($5))>0 OR strpos(lower(os.order_code),lower($5))>0)))
 AND (COALESCE($6,'')='' OR ($6='link_generated' AND recent.order_code IS NULL) OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND os.status=$6))
 ORDER BY latest.created_at DESC,l.id LIMIT 51 OFFSET $7
 )SELECT COALESCE(jsonb_agg(to_jsonb(s) ORDER BY link_created_at DESC,id),'[]'::jsonb) FROM selected s
 $q$,v_table,CASE WHEN v_slug='master' THEN 'AND o.user_id IN ($1::text,''516f255c-5b2a-4706-a0a9-d662c59c19b0'')' ELSE '' END)
 INTO v_result USING p_user_id,p_since,p_until,p_connection_id,p_search,p_status,p_offset;
 RETURN v_result;
END;$function$
;
CREATE OR REPLACE FUNCTION public.bryx_connect_tracking_page(p_user_id uuid, p_since date, p_until date, p_connection_id uuid DEFAULT NULL::uuid, p_search text DEFAULT ''::text, p_status text DEFAULT ''::text, p_offset integer DEFAULT 0, p_limit integer DEFAULT 10)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_slug text;v_table text;v_result jsonb;
BEGIN
 SELECT operation_slug INTO v_slug FROM public.bryx_memberships WHERE user_id=p_user_id AND active;
 IF v_slug IS NULL OR v_slug !~ '^[a-z][a-z0-9_]{0,39}$' OR (SELECT count(*) FROM public.bryx_memberships WHERE operation_slug=v_slug)<>1 THEN RAISE EXCEPTION 'Account unavailable' USING ERRCODE='42501';END IF;
 IF p_limit IS NULL OR p_limit NOT IN (10,30,50) THEN RAISE EXCEPTION 'Invalid page size' USING ERRCODE='22023';END IF;
 IF p_since IS NULL OR p_until IS NULL OR p_until<p_since OR p_until-p_since>365 OR p_offset NOT BETWEEN 0 AND 500000 OR length(COALESCE(p_search,''))>80 OR length(COALESCE(p_status,''))>80 THEN RAISE EXCEPTION 'Invalid filters' USING ERRCODE='22023';END IF;
 IF p_connection_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE id=p_connection_id AND user_id=p_user_id)THEN RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';END IF;
 v_table:=CASE WHEN v_slug='master' THEN 'orders' ELSE 'orders_'||v_slug END;
 EXECUTE format($q$
 WITH links AS MATERIALIZED(
 SELECT c.id,c.lead_id,c.created_at,c.product_name,c.offer_name,src.ad_id,
 (SELECT f.state FROM public.bryx_connect_future_orders f WHERE f.id=c.id AND f.user_id=$1) future_state,
 (SELECT f.customer FROM public.bryx_connect_future_orders f WHERE f.id=c.id AND f.user_id=$1) future_customer
 FROM public.bryx_connect_checkouts c LEFT JOIN public.bryx_connect_origins src ON src.id=c.origin_id AND src.user_id=$1 AND src.lead_id=c.lead_id
 WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.created_at >=($2::date::timestamp AT TIME ZONE 'America/Sao_Paulo') AND c.created_at <(($3::date+1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
 ), order_scope AS MATERIALIZED(
 SELECT ol.checkout_id,ol.order_code,o.customer,o.status,ol.first_received_at FROM public.bryx_connect_order_links ol
 LEFT JOIN public.%I o ON o.id=ol.order_code %s WHERE ol.user_id=$1 AND ol.attribution_status='linked'
 ), selected AS (
 SELECT l.id,l.phone,l.connection_id,cn.display_name connection_name,l.first_message_at,latest.created_at link_created_at,latest.product_name,latest.offer_name,latest.ad_id,
 recent.order_code,COALESCE(recent.status,CASE latest.future_state WHEN 'pending' THEN 'Pedido futuro' WHEN 'cancelled' THEN 'Cancelado' END) status,COALESCE(recent.customer,latest.future_customer) customer,latest.future_state,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)checkout_count,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)order_count
 FROM public.bryx_connect_leads l JOIN public.bryx_connect_connections cn ON cn.id=l.connection_id AND cn.user_id=$1
 JOIN LATERAL(SELECT * FROM links c WHERE c.lead_id=l.id ORDER BY c.created_at DESC,c.id DESC LIMIT 1)latest ON true
 LEFT JOIN LATERAL(SELECT os.* FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id ORDER BY os.first_received_at DESC,os.order_code LIMIT 1)recent ON true
 WHERE l.user_id=$1 AND ($4 IS NULL OR l.connection_id=$4)
 AND (COALESCE($5,'')='' OR strpos(l.phone,regexp_replace($5,'[^0-9]','','g'))>0 AND regexp_replace($5,'[^0-9]','','g')<>''
 OR strpos(lower(COALESCE(latest.future_customer,'')),lower($5))>0 OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND (strpos(lower(COALESCE(os.customer,'')),lower($5))>0 OR strpos(lower(os.order_code),lower($5))>0)))
 AND (COALESCE($6,'')='' OR ($6='link_generated' AND recent.order_code IS NULL AND latest.future_state IS NULL) OR ($6='Pedido futuro' AND latest.future_state='pending') OR ($6='Cancelado' AND latest.future_state='cancelled') OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND os.status=$6))

 ), page AS (SELECT * FROM selected ORDER BY link_created_at DESC,id LIMIT $8 OFFSET $7)
 SELECT jsonb_build_object('leads',COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY link_created_at DESC,id) FROM page s),'[]'::jsonb),'total',(SELECT count(*) FROM selected))
 $q$,v_table,CASE WHEN v_slug='master' THEN 'AND o.user_id IN ($1::text,''516f255c-5b2a-4706-a0a9-d662c59c19b0'')' ELSE '' END)
 INTO v_result USING p_user_id,p_since,p_until,p_connection_id,p_search,p_status,p_offset,p_limit;
 RETURN v_result;
END;$function$
;
CREATE OR REPLACE FUNCTION public.bryx_connect_tracking_summary(p_user_id uuid, p_since date, p_until date, p_connection_id uuid DEFAULT NULL::uuid, p_search text DEFAULT ''::text, p_status text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_slug text;v_table text;v_result jsonb;
BEGIN
 SELECT operation_slug INTO v_slug FROM public.bryx_memberships WHERE user_id=p_user_id AND active;
 IF v_slug IS NULL OR v_slug !~ '^[a-z][a-z0-9_]{0,39}$' OR (SELECT count(*) FROM public.bryx_memberships WHERE operation_slug=v_slug)<>1 THEN RAISE EXCEPTION 'Account unavailable' USING ERRCODE='42501';END IF;
 IF p_since IS NULL OR p_until IS NULL OR p_until<p_since OR p_until-p_since>365 OR length(COALESCE(p_search,''))>80 OR length(COALESCE(p_status,''))>80 THEN RAISE EXCEPTION 'Invalid filters' USING ERRCODE='22023';END IF;
 IF p_connection_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE id=p_connection_id AND user_id=p_user_id)THEN RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';END IF;
 v_table:=CASE WHEN v_slug='master' THEN 'orders' ELSE 'orders_'||v_slug END;
 EXECUTE format($q$
 WITH links AS MATERIALIZED(
 SELECT c.id,c.lead_id,c.created_at,c.product_name,c.offer_name,src.ad_id,
 (SELECT f.state FROM public.bryx_connect_future_orders f WHERE f.id=c.id AND f.user_id=$1) future_state,
 (SELECT f.customer FROM public.bryx_connect_future_orders f WHERE f.id=c.id AND f.user_id=$1) future_customer
 FROM public.bryx_connect_checkouts c LEFT JOIN public.bryx_connect_origins src ON src.id=c.origin_id AND src.user_id=$1 AND src.lead_id=c.lead_id
 WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.created_at >=($2::date::timestamp AT TIME ZONE 'America/Sao_Paulo') AND c.created_at <(($3::date+1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
 ), order_scope AS MATERIALIZED(
 SELECT ol.checkout_id,ol.order_code,o.customer,o.status,ol.first_received_at FROM public.bryx_connect_order_links ol
 LEFT JOIN public.%I o ON o.id=ol.order_code %s WHERE ol.user_id=$1 AND ol.attribution_status='linked'
 ), selected AS (
 SELECT l.id,l.phone,l.connection_id,cn.display_name connection_name,l.first_message_at,latest.created_at link_created_at,latest.product_name,latest.offer_name,latest.ad_id,
 recent.order_code,COALESCE(recent.status,CASE latest.future_state WHEN 'pending' THEN 'Pedido futuro' WHEN 'cancelled' THEN 'Cancelado' END) status,COALESCE(recent.customer,latest.future_customer) customer,latest.future_state,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)checkout_count,
 (SELECT count(*)::int FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id)order_count
 FROM public.bryx_connect_leads l JOIN public.bryx_connect_connections cn ON cn.id=l.connection_id AND cn.user_id=$1
 JOIN LATERAL(SELECT * FROM links c WHERE c.lead_id=l.id ORDER BY c.created_at DESC,c.id DESC LIMIT 1)latest ON true
 LEFT JOIN LATERAL(SELECT os.* FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id ORDER BY os.first_received_at DESC,os.order_code LIMIT 1)recent ON true
 WHERE l.user_id=$1 AND ($4 IS NULL OR l.connection_id=$4)
 AND (COALESCE($5,'')='' OR strpos(l.phone,regexp_replace($5,'[^0-9]','','g'))>0 AND regexp_replace($5,'[^0-9]','','g')<>''
 OR strpos(lower(COALESCE(latest.future_customer,'')),lower($5))>0 OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND (strpos(lower(COALESCE(os.customer,'')),lower($5))>0 OR strpos(lower(os.order_code),lower($5))>0)))
 AND (COALESCE($6,'')='' OR ($6='link_generated' AND recent.order_code IS NULL AND latest.future_state IS NULL) OR ($6='Pedido futuro' AND latest.future_state='pending') OR ($6='Cancelado' AND latest.future_state='cancelled') OR EXISTS(SELECT 1 FROM public.bryx_connect_checkouts c JOIN order_scope os ON os.checkout_id=c.id WHERE c.discarded_at IS NULL AND c.user_id=$1 AND c.lead_id=l.id AND os.status=$6))

 ), cohort_orders AS MATERIALIZED (
 SELECT o.* FROM jsonb_to_recordset(public.bryx_connect_confirmations($1)) o(id text,status text,lead_id uuid,ad_id text,completed_at timestamptz,future boolean)
 JOIN selected l ON l.id=o.lead_id
 ), completed AS (SELECT * FROM cohort_orders WHERE lower(btrim(status))='completo')
 SELECT jsonb_build_object(
 'leads',(SELECT count(*) FROM selected),'identifiedLeads',(SELECT count(*) FROM selected WHERE ad_id IS NOT NULL),
 'scheduled',(SELECT count(*) FROM cohort_orders),'identifiedScheduled',(SELECT count(*) FROM cohort_orders WHERE ad_id IS NOT NULL),
 'completed',(SELECT count(*) FROM completed),'identifiedCompleted',(SELECT count(*) FROM completed WHERE ad_id IS NOT NULL),
 'leadsWithOrders',(SELECT count(DISTINCT lead_id) FROM cohort_orders),
 'unknownCompletionTimes',(SELECT count(*) FROM completed WHERE completed_at IS NULL),
 'unknownLeadTimes',(SELECT count(*) FROM selected WHERE first_message_at IS NULL))
 $q$,v_table,CASE WHEN v_slug='master' THEN 'AND o.user_id IN ($1::text,''516f255c-5b2a-4706-a0a9-d662c59c19b0'')' ELSE '' END)
 INTO v_result USING p_user_id,p_since,p_until,p_connection_id,p_search,p_status;
 RETURN v_result;
END;$function$
;
*/
