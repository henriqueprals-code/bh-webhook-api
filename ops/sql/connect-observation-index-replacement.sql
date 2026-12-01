-- Replace the last_observed_at B-tree with an owner/connection lookup.
-- No application function reads or orders by last_observed_at; ingestion still
-- advances this timestamp exactly as before. Existing PK/unique constraints
-- and first-message / first-observed pagination indexes remain in place.
-- This allows HOT updates when heap pages have free space; actual benefit varies.
-- The migration checks exact lead pages across active operations transactionally.
BEGIN;
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='25s';
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
CREATE TEMP TABLE bryx_index_swap_pages ON COMMIT DROP AS
 SELECT m.user_id,v.off,public.bryx_connect_list_leads(m.user_id,NULL,'',v.off) payload
 FROM public.bryx_memberships m CROSS JOIN (VALUES(0),(50),(500)) v(off) WHERE m.active;
CREATE INDEX bryx_connect_leads_owner_connection ON public.bryx_connect_leads(user_id,connection_id);
DROP INDEX public.bryx_connect_leads_recent;
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM bryx_index_swap_pages b WHERE public.bryx_connect_list_leads(b.user_id,NULL,'',b.off) IS DISTINCT FROM b.payload)
 THEN RAISE EXCEPTION 'Index replacement changed lead list';END IF;
 IF EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.bryx_connect_leads'::regclass AND NOT convalidated)
 THEN RAISE EXCEPTION 'Lead constraint is not validated';END IF;
END;$verify$;
COMMIT;

-- Rollback if performance regresses:
-- BEGIN;
-- SET LOCAL lock_timeout='2s';
-- CREATE INDEX bryx_connect_leads_recent ON public.bryx_connect_leads(user_id,connection_id,last_observed_at DESC);
-- DROP INDEX public.bryx_connect_leads_owner_connection;
-- COMMIT;
