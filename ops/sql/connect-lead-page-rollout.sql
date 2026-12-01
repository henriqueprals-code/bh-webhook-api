-- Rollout of the Master lead-list pilot to all active operations.
-- Before/after payload comparison at offsets 0,50,500 is enforced transactionally.
-- Nonempty search and scope/authorization checks are unchanged.
BEGIN;
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='20s';
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
CREATE TEMP TABLE bryx_leads_rollout_before ON COMMIT DROP AS
 SELECT m.user_id,v.off,public.bryx_connect_list_leads(m.user_id,NULL,'',v.off) payload
 FROM public.bryx_memberships m CROSS JOIN (VALUES(0),(50),(500)) v(off) WHERE m.active;
CREATE OR REPLACE FUNCTION public.bryx_connect_list_leads(p_user_id uuid, p_connection_id uuid DEFAULT NULL::uuid, p_search text DEFAULT ''::text, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_result jsonb;v_search text;v_national text;v_alternate text;
BEGIN
 IF p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 500000 OR length(COALESCE(p_search,''))>80 THEN RAISE EXCEPTION 'Invalid search' USING ERRCODE='22023';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.bryx_memberships WHERE user_id=p_user_id AND active) THEN RAISE EXCEPTION 'Account unavailable' USING ERRCODE='42501';END IF;
 IF p_connection_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE user_id=p_user_id AND id=p_connection_id) THEN RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';END IF;
 IF COALESCE(p_search,'') !~ '^[0-9[:space:]+()./-]*$' THEN RETURN '[]'::jsonb;END IF;
 v_search:=regexp_replace(COALESCE(p_search,''),'[^0-9]','','g');
 -- Recognize both Brazilian mobile formats without changing the saved phone.
 v_national:=CASE WHEN v_search ~ '^55[0-9]{10,11}$' THEN substr(v_search,3) ELSE v_search END;
 v_alternate:=CASE
  WHEN v_national ~ '^[1-9][0-9]9[6-9][0-9]{7}$' THEN left(v_national,2)||substr(v_national,4)
  WHEN v_national ~ '^[1-9][0-9][6-9][0-9]{7}$' THEN left(v_national,2)||'9'||substr(v_national,3)
 END;
 IF v_search='' THEN
 WITH candidates AS MATERIALIZED (
 SELECT l.id,l.phone,l.connection_id,c.display_name AS connection_name,c.status AS connection_status,l.first_observed_at,l.first_message_at
 FROM public.bryx_connect_leads l
 JOIN public.bryx_connect_connections c ON c.user_id=l.user_id AND c.id=l.connection_id
 WHERE l.user_id=p_user_id AND (p_connection_id IS NULL OR l.connection_id=p_connection_id)
 ORDER BY l.first_message_at DESC NULLS LAST,l.first_observed_at DESC,l.id LIMIT 51 OFFSET p_offset
), page AS (
 SELECT l.*,o.ad_id,o.source_app,(o.id IS NOT NULL) AS identified
 FROM candidates l
 LEFT JOIN LATERAL(SELECT x.id,x.ad_id,x.source_app FROM public.bryx_connect_origins x
 WHERE x.user_id=p_user_id AND x.lead_id=l.id ORDER BY x.observed_at DESC,x.id DESC LIMIT 1) o ON true
) SELECT COALESCE(jsonb_agg(to_jsonb(p)||jsonb_build_object(
 'future_count',(SELECT count(*) FROM public.bryx_connect_future_orders f WHERE f.user_id=p_user_id AND f.lead_id=p.id AND f.state='pending'),
 'checkout_count',(SELECT count(*) FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=p_user_id AND c.lead_id=p.id),
 'order_count',(SELECT count(*) FROM public.bryx_connect_checkouts c JOIN public.bryx_connect_order_links ol ON ol.checkout_id=c.id AND ol.user_id=p_user_id AND ol.attribution_status='linked' WHERE c.discarded_at IS NULL AND c.user_id=p_user_id AND c.lead_id=p.id)
 ) ORDER BY p.first_message_at DESC NULLS LAST,p.first_observed_at DESC,p.id),'[]'::jsonb) INTO v_result FROM page p;
 ELSE
 WITH page AS (
  SELECT l.id,l.phone,l.connection_id,c.display_name AS connection_name,c.status AS connection_status,l.first_observed_at,l.first_message_at,o.ad_id,o.source_app,(o.id IS NOT NULL) AS identified
  FROM public.bryx_connect_leads l
  JOIN public.bryx_connect_connections c ON c.user_id=l.user_id AND c.id=l.connection_id
  LEFT JOIN LATERAL(SELECT x.id,x.ad_id,x.source_app FROM public.bryx_connect_origins x
   WHERE x.user_id=l.user_id AND x.lead_id=l.id ORDER BY x.observed_at DESC,x.id DESC LIMIT 1) o ON true
  WHERE l.user_id=p_user_id AND (p_connection_id IS NULL OR l.connection_id=p_connection_id)
   AND (v_search='' OR l.phone LIKE '%'||v_search||'%' OR l.phone IN (v_alternate,'55'||v_alternate) OR o.ad_id LIKE '%'||v_search||'%')
  ORDER BY l.first_message_at DESC NULLS LAST,l.first_observed_at DESC,l.id LIMIT 51 OFFSET p_offset
 ) SELECT COALESCE(jsonb_agg(to_jsonb(p)||jsonb_build_object(
 'future_count',(SELECT count(*) FROM public.bryx_connect_future_orders f WHERE f.user_id=p_user_id AND f.lead_id=p.id AND f.state='pending'),
 'checkout_count',(SELECT count(*) FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=p_user_id AND c.lead_id=p.id),
 'order_count',(SELECT count(*) FROM public.bryx_connect_checkouts c JOIN public.bryx_connect_order_links ol ON ol.checkout_id=c.id AND ol.user_id=p_user_id AND ol.attribution_status='linked' WHERE c.discarded_at IS NULL AND c.user_id=p_user_id AND c.lead_id=p.id)
 ) ORDER BY p.first_message_at DESC NULLS LAST,p.first_observed_at DESC,p.id),'[]'::jsonb) INTO v_result FROM page p;
 END IF;
 RETURN v_result;
END;$function$
;
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM bryx_leads_rollout_before b WHERE public.bryx_connect_list_leads(b.user_id,NULL,'',b.off) IS DISTINCT FROM b.payload)
 THEN RAISE EXCEPTION 'Rollout would change lead results';END IF;
END;$verify$;
COMMIT;

-- Rollback to Master-only pilot:
/*
CREATE OR REPLACE FUNCTION public.bryx_connect_list_leads(p_user_id uuid, p_connection_id uuid DEFAULT NULL::uuid, p_search text DEFAULT ''::text, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_result jsonb;v_search text;v_national text;v_alternate text;
BEGIN
 IF p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 500000 OR length(COALESCE(p_search,''))>80 THEN RAISE EXCEPTION 'Invalid search' USING ERRCODE='22023';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.bryx_memberships WHERE user_id=p_user_id AND active) THEN RAISE EXCEPTION 'Account unavailable' USING ERRCODE='42501';END IF;
 IF p_connection_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE user_id=p_user_id AND id=p_connection_id) THEN RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';END IF;
 IF COALESCE(p_search,'') !~ '^[0-9[:space:]+()./-]*$' THEN RETURN '[]'::jsonb;END IF;
 v_search:=regexp_replace(COALESCE(p_search,''),'[^0-9]','','g');
 -- Recognize both Brazilian mobile formats without changing the saved phone.
 v_national:=CASE WHEN v_search ~ '^55[0-9]{10,11}$' THEN substr(v_search,3) ELSE v_search END;
 v_alternate:=CASE
  WHEN v_national ~ '^[1-9][0-9]9[6-9][0-9]{7}$' THEN left(v_national,2)||substr(v_national,4)
  WHEN v_national ~ '^[1-9][0-9][6-9][0-9]{7}$' THEN left(v_national,2)||'9'||substr(v_national,3)
 END;
 IF v_search='' AND EXISTS(SELECT 1 FROM public.bryx_memberships WHERE user_id=p_user_id AND operation_slug='master') THEN
 WITH candidates AS MATERIALIZED (
 SELECT l.id,l.phone,l.connection_id,c.display_name AS connection_name,c.status AS connection_status,l.first_observed_at,l.first_message_at
 FROM public.bryx_connect_leads l
 JOIN public.bryx_connect_connections c ON c.user_id=l.user_id AND c.id=l.connection_id
 WHERE l.user_id=p_user_id AND (p_connection_id IS NULL OR l.connection_id=p_connection_id)
 ORDER BY l.first_message_at DESC NULLS LAST,l.first_observed_at DESC,l.id LIMIT 51 OFFSET p_offset
), page AS (
 SELECT l.*,o.ad_id,o.source_app,(o.id IS NOT NULL) AS identified
 FROM candidates l
 LEFT JOIN LATERAL(SELECT x.id,x.ad_id,x.source_app FROM public.bryx_connect_origins x
 WHERE x.user_id=p_user_id AND x.lead_id=l.id ORDER BY x.observed_at DESC,x.id DESC LIMIT 1) o ON true
) SELECT COALESCE(jsonb_agg(to_jsonb(p)||jsonb_build_object(
 'future_count',(SELECT count(*) FROM public.bryx_connect_future_orders f WHERE f.user_id=p_user_id AND f.lead_id=p.id AND f.state='pending'),
 'checkout_count',(SELECT count(*) FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=p_user_id AND c.lead_id=p.id),
 'order_count',(SELECT count(*) FROM public.bryx_connect_checkouts c JOIN public.bryx_connect_order_links ol ON ol.checkout_id=c.id AND ol.user_id=p_user_id AND ol.attribution_status='linked' WHERE c.discarded_at IS NULL AND c.user_id=p_user_id AND c.lead_id=p.id)
 ) ORDER BY p.first_message_at DESC NULLS LAST,p.first_observed_at DESC,p.id),'[]'::jsonb) INTO v_result FROM page p;
 ELSE
 WITH page AS (
  SELECT l.id,l.phone,l.connection_id,c.display_name AS connection_name,c.status AS connection_status,l.first_observed_at,l.first_message_at,o.ad_id,o.source_app,(o.id IS NOT NULL) AS identified
  FROM public.bryx_connect_leads l
  JOIN public.bryx_connect_connections c ON c.user_id=l.user_id AND c.id=l.connection_id
  LEFT JOIN LATERAL(SELECT x.id,x.ad_id,x.source_app FROM public.bryx_connect_origins x
   WHERE x.user_id=l.user_id AND x.lead_id=l.id ORDER BY x.observed_at DESC,x.id DESC LIMIT 1) o ON true
  WHERE l.user_id=p_user_id AND (p_connection_id IS NULL OR l.connection_id=p_connection_id)
   AND (v_search='' OR l.phone LIKE '%'||v_search||'%' OR l.phone IN (v_alternate,'55'||v_alternate) OR o.ad_id LIKE '%'||v_search||'%')
  ORDER BY l.first_message_at DESC NULLS LAST,l.first_observed_at DESC,l.id LIMIT 51 OFFSET p_offset
 ) SELECT COALESCE(jsonb_agg(to_jsonb(p)||jsonb_build_object(
 'future_count',(SELECT count(*) FROM public.bryx_connect_future_orders f WHERE f.user_id=p_user_id AND f.lead_id=p.id AND f.state='pending'),
 'checkout_count',(SELECT count(*) FROM public.bryx_connect_checkouts c WHERE c.discarded_at IS NULL AND c.user_id=p_user_id AND c.lead_id=p.id),
 'order_count',(SELECT count(*) FROM public.bryx_connect_checkouts c JOIN public.bryx_connect_order_links ol ON ol.checkout_id=c.id AND ol.user_id=p_user_id AND ol.attribution_status='linked' WHERE c.discarded_at IS NULL AND c.user_id=p_user_id AND c.lead_id=p.id)
 ) ORDER BY p.first_message_at DESC NULLS LAST,p.first_observed_at DESC,p.id),'[]'::jsonb) INTO v_result FROM page p;
 END IF;
 RETURN v_result;
END;$function$
;
*/
